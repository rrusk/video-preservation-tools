#!/usr/bin/env python3
"""
judge_dropouts.py - Decide, for each dropout event found in a DV
    capture, whether the 2008 DVD transfer of the same tape shows it too.

A defect present in both captures is on the tape: a recapture cannot help,
but a single-field defect may be repairable in place. A defect present only
in the DV came from that playback -- a head clog, a tracking error, that day's
RF dropouts -- and a recapture might cure it. Telling the two apart by eye
means opening both captures at every event; this does it from the event list.

Method: for every event, the same measurement the detector used is computed
on the DVD over a window around the aligned time from the pair's
alignment.json (its drift model and side convention are read by
examine_bookmarks.py's helpers), and judged on the DVD's own terms -- against
the DVD's local baseline and with absolute floors -- because the DVD is a
softer copy: MPEG-2 coding attenuates a defect and smears it across the
B-frames that reference the damaged picture, so a DVD-to-DV ratio would
under-count real tape damage, and a ratio to a near-zero baseline in a static
shot would over-count nothing. The DVD is searched a few frames either side of
the mapped time and, for field events, one band either side, because the
alignment is a drift model between confirmed points and the two pictures can
sit a few lines apart. DVD frames are located by their own timestamps, not by
counting from the requested seek: ffmpeg's seek into an MPEG-PS lands a few
frames off, and the alignment's times are on the rebased timeline (the file's
start time subtracted) that mpv and ffmpeg -ss use.

    field        a frame in the searched region whose intra-frame field
                 disparity clears --dvd-field-floor, is --dvd-jump x the
                 band's window median, and whose two fields changed
                 asymmetrically (--dvd-asym); the same signature the
                 detector requires on the DV, minus edge sharpness
    line         a line pair within --dvd-line-rows of the DV's rows whose
                 field disparity clears --dvd-line-floor and is
                 --dvd-line-jump x both the frame's other lines and its own
                 level across the window; or a line there that is the same
                 field's line above it copied over a run of pixels while
                 unlike both lines beside it, the lines above and below it
                 quiet among their own -- a dropout compensator's fill,
                 which the window test misses when a strong edge is
                 drifting through those rows; or, for damage a band wide,
                 the DV's rows taken together, lifted over the band's own
                 level across the window and over its level in the frames
                 beside (a moving object combs its band for as long as it
                 moves, a dropout is gone by the next frame); or, for a
                 field damaged across the frame, a frame whose line median
                 clears --dvd-whole-floor and twice the window's
    band         the DV's band, and one either side, measured on the DVD the
                 same way the detector measured it: frame difference at least
                 8, 2.5x the median of the frame's other bands, 2.5x its own
                 level over the preceding frames, and falling back below half
                 of it afterwards. A band lifted on the DVD too is reported
                 but is not a verdict: this measures the same quantity on the
                 same footage twice, so high in both is as consistent with the
                 picture moving as with the tape being damaged. Only a DVD
                 showing nothing there concludes anything -- DV only
    blank        frame-mean luma dips --dvd-luma-dip below the window median
    flash+blank  a dip of --dvd-luma-dip below the median (the recorder clips
                 the flash and mutes to grey; the rise is reported only)
    corrupt      frame-to-frame luma difference at least --dvd-ydif-floor and
    spike        --dvd-ydif-jump x its window median; or, where the DV's
                 own pictures are disturbed across the event and the DVD
                 carries ordinary pictures across it, DV only -- the
                 question a signal loss is judged by, asked of a burst.
                 Both transfers disturbed together does not settle it: a
                 pan past a chain-link fence disturbs both
    break        for every whole-frame event: the last good DV frame before
                 and the first good after are found on the DVD by picture,
                 and the DVD frames between them sorted into picture,
                 disturbed, black, grey and frame hold; a loss on the DV
                 (flat frames) that the DVD shows or omits is on DVD, one
                 the DVD carries pictures across is DV only

Verdicts:
    on DVD        the DVD shows the signature -- tape damage; a recapture
                  cannot help (a single-field event may be repairable)
    DV only       the DVD shows nothing unusual there -- recapture candidate
    same picture  no measured signature and the DV's own frames through the
                  event are all on the DVD: the footage itself, not a loss
    inconclusive  something is there but short of the signature, or the DVD
                  window could not be read; look with dual_compare.sh
    misaligned    the pictures a second either side of the event do not
                  match, so the drift model is wrong there (typically at a
                  recording break) and no verdict is offered

A DV event can itself be a false alarm -- a dark scene grazing the blank
threshold, a chain-link fence exciting the corruption detector -- and this
tool cannot know that; the DVD then shows nothing or the same content. The
side-by-side view is the check: identical ordinary pictures mean nothing to
recapture.

Usage:
    detect_dropouts.py capture.dv --lines --events-json events.json
    judge_dropouts.py --events events.json --stills stills/ \\
        --alignment /path/to/DVDs/<stem>_trimmed.annotations/alignment.json
"""
from __future__ import annotations

import argparse
import json
import math
import os
import re
import statistics
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import detect_dropouts as dd            # noqa: E402
from frame_access import (ReadFailed, Tile, compose_png, decode, dimensions, dv_frames,  # noqa: E402
                          dvd_select, render_tiles, take_failures, write_image)
import shlex
import subprocess
dd.shlex, dd.subprocess = shlex, subprocess  # used through the module alias above
from examine_bookmarks import resolve_dvd   # noqa: E402
import functools

__version__ = "1.0.0"

# The provenance an anchor point is saved with. The alignment files already
# hold points saved under this name, and blink_align.py recognises a
# review-accepted point by it.
ANCHOR_SOURCE = "classify_events_against_dvd"

CONTEXT_DEFAULT = 2.0      # seconds of window either side of the event
SEARCH_FRAMES_DEFAULT = 6  # DVD frames either side of the mapped event
# DVD-side signature thresholds. Calibrated on the 2008 DVD of
# On one two-hour Hi8 tape the confirmed one-field dropout measured 47.2 in its
# band against a window median of 10.6, asymmetry 2.5 (the DV: 104, 4.9);
# quiet and moving scenes elsewhere stayed under 10 with asymmetry 1.0-1.2,
# and a static shot's median can fall to ~1, which is why a floor is needed.
DVD_FIELD_FLOOR_DEFAULT = 15.0
DVD_JUMP_DEFAULT = 2.5
DVD_ASYM_DEFAULT = 2.0
DVD_LUMA_DIP_DEFAULT = 15.0
DVD_FLASH_DEFAULT = 20.0
DVD_YDIF_FLOOR_DEFAULT = 20.0
DVD_YDIF_JUMP_DEFAULT = 2.5
DVD_LINE_FLOOR_DEFAULT = 8.0    # line events: DVD line disparity must reach this (MPEG-2
                                # smooths a hairline; the DV's 12.7 read 9-14 on the DVD)
DVD_LINE_JUMP_DEFAULT = 3.0     # and be this x the DVD frame's line median AND this x
                                # the same line's median across the window
DVD_LINE_ROWS_DEFAULT = 3       # line pairs searched above and below the DV's rows: the two
                                # pictures can sit a few lines apart
DVD_WHOLE_FLOOR_DEFAULT = 20.0  # a DVD frame whose median line disparity reaches this, and
DVD_WHOLE_JUMP = 2.0            # this x the window's, has a field damaged throughout: fine
                                # texture (a chain-link fence) holds every frame near 25 and
                                # the damaged one at 50-75, a pan lifts the window with it
DVD_CHROMA_RATIO = 3.0          # a chroma-led line event: the rows' colour must depart from the frame's
DVD_CHROMA_FLOOR = 6.0          # by this much and this many times the rest of the picture, and
DVD_CHROMA_LOCAL = 2.0          # by this much more than the same rows do in the frames just outside
DVD_CHROMA_GAP = 2              # the event, this many frames either way. Standing out of the frame is
DVD_CHROMA_REACH = 3            # what a coloured object does: 20 of 2400 random bands of ordinary DVD
                                # footage (0.8%) reach the floor and the ratio, the worst at 5.1x the
                                # rest of the picture, and none of the 2400 reach the local contrast
                                # as well -- the highest there is 1.50. No confirmed chroma dropout
                                # has been measured yet, so the positive side rests on the shape of
                                # the rule, not on a known case
DVD_ROW_FLOOR = 8.0             # row-band events: the DVD band's frame difference must reach this,
DVD_ROW_RATIO = 2.5             # be this x the median of the frame's other bands (spatial),
DVD_ROW_JUMP = 2.5              # this x its own level over the preceding frames (temporal), and
DVD_ROW_RETURN = 0.5            # fall back below this share of it afterwards -- the three tests the
DVD_ROW_WIN = 15                # detector applies on the DV, over this many frames either way.
                                # Mirroring the DV's own ratios put 0.023% of 35250 band-frames of
                                # ordinary DVD footage over the line; without the return test, 0.23%
DVD_WHOLE_REACH = 3             # frames either side of the mapped frame that rule examines
DVD_COPY_RATIO = 0.25           # a line is a compensator's fill when its difference from the same
                                # field's line above is at most this x its difference from the
                                # lines beside it (the DVD read 0.02 on a confirmed fill),
DVD_COPY_FLOOR = 30.0           # that difference from the lines beside at least this,
DVD_COPY_ISOLATION = 0.25       # the lines above and below (same field) differing from their
                                # own neighbours by at most this x it -- a pan combs every row
                                # alike, a fill is one row out of place -- and all of it
DVD_COPY_MIN_RUN = 48           # over a run at least this wide, judged
DVD_COPY_BOX = 16               # through a box filter this wide (a fill can end mid-line),
DVD_COPY_MAX_ROWS = 6           # for a DV event this tall at most: a partial-line fill is a
                                # one- or two-line thing; wider damage has the disparity rule
DVD_BAND_MIN_ROWS = 7           # a DV event from this tall up to DVD_WHOLE_MIN_ROWS is judged as a
                                # band as well: too wide for one line to stand out of the frame's
                                # other lines, too narrow to lift the frame's own median. Its rows
DVD_BAND_FLOOR = 8.0            # are taken together -- their median disparity must reach this, be
DVD_BAND_JUMP = 2.5             # this x the band's own level across the window, and
DVD_BAND_LOCAL = 2.0            # this x its level in the frames just outside the event: a dropout
DVD_BAND_GAP = 2                # is gone by the next frame, where an object combing as it moves
DVD_BAND_REACH = 3              # keeps the band lifted for several. Without that last test, catching
                                # a confirmed band (2.7x its window) needed thresholds that 4.5% of
                                # random bands of ordinary footage reached; with it, 0.4%
TOP_LINE_ROWS = 8               # a single-field event within the first lines of the picture, this
                                # tall at most, lies in the overscan: minor whichever transfer has it
REPAIR_MAX_FRAMES = 3           # an on-DVD single-field event up to this long is a repair candidate


def fallback_repair(kind: str, n: int, field: str | None, rows: str | None, short: bool = False) -> str:
    """What is left for a DV-only event if a recapture (or a donor splice)
    is damaged there too: the single-field fill a REPAIR would get -- one
    field, up to REPAIR_MAX_FRAMES frames -- or an edit. `short` is the
    form for a still's banner."""
    if kind in ("field", "line") and rows and n <= REPAIR_MAX_FRAMES:
        if short:
            return f"single-field fill: {field or '?'} lines, rows {rows}" + (f", {n} frames" if n > 1 else "")
        return (f"single-field fill in this capture: {field or '?'} lines, rows {rows}"
                + (f", {n} consecutive frames each from the nearest clean ones" if n > 1 else ""))
    if short:
        return "no field to fill (whole frame): an edit"
    return f"no field to fill ({kind}, whole frame, {n} frame(s)): an edit, or the frame(s) replaced from their neighbours"
                                # (each frame filled from the nearest clean ones); longer is an edit
REVIEW_VERDICTS = ("confirmed-dv-only", "confirmed-shared", "normal-scene", "uncertain")
DVD_WHOLE_MIN_ROWS = 160        # and only for a DV event spanning at least this many rows: the
                                # same signature on both sides, not a hairline against the
                                # DVD's own playback glitch


@functools.lru_cache(maxsize=None)
def dv_bytes(path: str) -> int:
    """A raw DV capture's frame size: 120000 bytes NTSC, 144000 PAL, by its
    probed rate verified against its size (detect_dropouts); NTSC when the
    file cannot be read that way."""
    try:
        return dd.raw_dv_frame_bytes(path, dd.probe_fps(path)) or 120000
    except (OSError, ValueError, SystemExit):
        return 120000


def hms(secs: float) -> str:
    # A moment before the start of a file (a point before DV frame 0) is
    # shown signed; floor division would print -0.434 s as -1:59:59.566.
    sign, secs = ("-", -secs) if secs < 0 else ("", secs)
    h = int(secs // 3600)
    m = int((secs % 3600) // 60)
    return f"{sign}{h:02d}:{m:02d}:{secs % 60:06.3f}"


def median(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else 0.0


def probe_start_time(path: str) -> float:
    """Format-level start time: what ffmpeg -ss and mpv subtract from pts."""
    out = decode(["ffprobe", "-v", "error", "-show_entries", "format=start_time",
                  "-of", "default=nw=1:nk=1", path], path).stdout.decode()
    try:
        return float(out.strip())
    except ValueError:
        return 0.0


def dvd_coverage(path: str, start_time: float) -> tuple[float, float]:
    """(first, last): the moments, from the start of the file as the tools
    count them, of a transfer's first and last frames. A DVD made from a
    tape is often shorter than a capture of it: past its last frame there is
    nothing to compare, and a measurement there would read frames from
    another moment."""
    head = decode(["ffmpeg", "-nostdin", "-v", "info", "-copyts", "-i", path, "-an", "-vf", "showinfo",
                   "-frames:v", "1", "-f", "null", "-"], path).stderr.decode("utf-8", "replace")
    first = re.findall(r"pts_time:(-?[0-9.]+)", head)
    duration = float(decode(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                             "-of", "default=nw=1:nk=1", path], path).stdout.decode().strip())
    # The container's duration is its longest stream's: the audio can run on
    # past the last picture, so the tail is searched further back until a
    # picture is found, and the last one found is the last there is.
    last: list[str] = []
    for back in (5.0, 30.0, 120.0, 600.0, None):
        seek = ["-ss", f"{max(0.0, duration - back):.3f}"] if back is not None else []
        tail = decode(["ffmpeg", "-nostdin", "-v", "info", *seek, "-copyts", "-i", path, "-map", "0:v:0",
                       "-vf", "showinfo", "-f", "null", "-"], path).stderr.decode("utf-8", "replace")
        last = re.findall(r"pts_time:(-?[0-9.]+)", tail)
        if last or back is None or back >= duration:
            break
    if not first or not last:
        raise ValueError(f"{path}: its first and last frames could not be found")
    return float(first[0]) - start_time, float(last[-1]) - start_time


def outside_dvd(d0: float, d1: float, cover: tuple[float, float], fps: float) -> bool:
    """Whether an event mapped to the DVD moments [d0, d1) lies mostly
    outside the transfer (`cover`): fewer than half its frames fall between
    the DVD's first frame and its last. One a frame or two over an end --
    the DVD's picture starts a few frames after its audio -- is still judged
    on the frames the DVD has."""
    n = max(1, round((d1 - d0) * fps))
    half = 0.5 / fps
    covered = sum(1 for k in range(n) if cover[0] - half <= d0 + k / fps <= cover[1] + half)
    return covered * 2 < n


def judged_whole(ev: dict) -> bool:
    """Whether an event is a whole-frame question -- what happened between
    the good pictures either side -- the only kind the break walk answers."""
    return not (ev["type"] in ("field", "band") or (ev["type"] == "line" and ev.get("rows")))


def settle_coverage(events: list[dict], base: dict, sign: int, cover: tuple[float, float], fps: float,
                    declined: list[dict], analyse):
    """The break anchors and which events the DVD does not cover, settled
    together: (the model with the anchors in, the points added, the break
    analyses of the covered whole-frame events, the indices of the events
    outside the transfer).

    Coverage depends on the model, since an event is mapped by it, and the
    model on coverage, since only a covered event's break may add an anchor.
    So: the covered events' breaks are analysed (`analyse(index, event,
    offset)`, each event at most once, mapped by the model of the round it
    is first covered in -- `base` at first), their anchors put in, and
    coverage worked out again on the result;
    until it no longer changes, an event that moved out has its anchor
    taken away, and one that moved in is analysed. At the end every event's
    mapped DVD time, on the returned model, is inside the transfer exactly
    when the event is not in the returned set. A model that does not settle
    -- coverage coming back to an earlier answer -- is an error rather than a
    guess, naming the events that change sides. There are finitely many
    answers, and one that comes back is caught, so no limit on the rounds is
    needed: a long chain -- each event covered moving the next one in --
    settles however many rounds it takes."""
    def outside_on(model: dict) -> frozenset:
        out = set()
        for i, ev in enumerate(events, 1):
            t0, t1 = float(ev["start_secs"]), float(ev["end_secs"])
            off = offset_for_dv(model, sign, t0)
            if outside_dvd(t0 + sign * off, t1 + sign * off, cover, fps):
                out.add(i)
        return frozenset(out)

    done: dict = {}
    outside = outside_on(base)
    seen = [outside]
    model = base
    while True:
        for i, ev in enumerate(events, 1):
            if i not in outside and i not in done and judged_whole(ev):
                done[i] = analyse(i, ev, offset_for_dv(model, sign, float(ev["start_secs"])))
        breaks = {i: b for i, b in done.items() if i not in outside}
        model, points = alignment_with_anchors(
            base, sign, [{"index": i, "break": b[2]} for i, b in breaks.items() if not isinstance(b, Exception)],
            fps, declined)
        now = outside_on(model)
        if now == outside:
            return model, points, breaks, set(outside)
        if now in seen:
            flips = sorted(set().union(*seen) - set.intersection(*(set(x) for x in seen)))
            raise ValueError("whether the DVD covers event(s) " + ", ".join(f"#{i}" for i in flips)
                             + " does not settle: their own break anchors move them across the transfer's end")
        seen.append(now)
        outside = now


def frame_range(pts: list[float], start_time: float, t0: float, t1: float,
                search: int) -> tuple[int, int]:
    """Indices [lo, hi] of the frames whose rebased pts fall in [t0, t1],
    widened by `search` frames each side; (-1, -1) if none are in range."""
    rebased = [p - start_time for p in pts]
    inside = [i for i, t in enumerate(rebased) if t0 - 1e-3 <= t < t1 + 1e-3]
    if not inside:
        # The event is a single instant between two frames: take the nearest.
        i = min(range(len(rebased)), key=lambda k: abs(rebased[k] - t0)) if rebased else -1
        if i < 0:
            return -1, -1
        inside = [i]
    return max(0, inside[0] - search), min(len(pts) - 1, inside[-1] + search)


def thumbnail(path: str, secs: float, is_dv: bool, fps: float) -> list[float] | None:
    """A 16x12 grey thumbnail of the frame at `secs`, as a flat list -- coarse
    enough that fine texture (a chain-link fence) does not alias between the
    two transfers. Raw DV is read by frame offset (exact); the DVD by
    timestamp, the frame nearest `secs` from the start of the file. A seek
    alone would not do: in an MPEG program stream it lands on a keyframe as
    much as a GOP past the moment asked for, so the read seeks well before it
    (frame_access.dvd_seek) and selects by pts, as gray_frame does."""
    if is_dv:
        out = b"".join(dv_frames(path, round(secs * fps), 1, (16, 12), dv_bytes(path)))
    else:
        out = dvd_select(path, f"{secs + probe_start_time(path) - 0.5 / fps:.4f}", 1, (16, 12), fps)
    return [float(b) for b in out[:192]] if len(out) >= 192 else None


def correlation(x: list[float], y: list[float]) -> float:
    mx, my = sum(x) / len(x), sum(y) / len(y)
    sx = sum((v - mx) ** 2 for v in x) ** 0.5
    sy = sum((v - my) ** 2 for v in y) ** 0.5
    if sx < 1e-6 or sy < 1e-6:
        return 1.0 if sx < 1e-6 and sy < 1e-6 else 0.0
    return sum((a - mx) * (b - my) for a, b in zip(x, y)) / (sx * sy)


BLINK_REACH = 10.0               # seconds: a blink's reading this close vouches for the alignment


def blink_trusted(p: dict) -> bool:
    """Whether an alignment point stands as a blink's measurement: saved
    from a blink or confirmed by one, and not contested by a later reading
    since (a contested point waits for a blink of its own)."""
    source = str(p.get("saved_by", ""))
    settled = max(str(p.get("blink_confirmed_at") or ""),
                  str(p.get("reviewed_at") or "") if source.startswith("blink_compare.sh") else "")
    if not settled:
        return False
    return not (p.get("contested_at") and str(p["contested_at"]) > settled)


def break_spans(results: list[dict], fps: float) -> list[tuple[float, float]]:
    """The DV spans of the recording breaks and signal losses a judging run
    found -- from the last good frame before to the first good one after,
    with flat frames between -- as build_dropout_findings.recorded_breaks
    reads them back from verdicts.json."""
    spans = []
    for r in results:
        b = r.get("break")
        if b and int(b.get("dv_between_flat") or 0) >= BREAK_MIN_FLAT:
            spans.append((int(b["dv_last_good"]) / fps, int(b["dv_first_good"]) / fps))
    return spans


def blink_checked(alignment: dict, sign: int, t_dv: float, fps: float,
                  breaks: list[tuple[float, float]] = ()) -> bool:
    """Whether a blink has measured or confirmed the alignment within
    BLINK_REACH of DV moment `t_dv`, on the same stretch: a point that
    stands as a blink's measurement (blink_trusted), with no recorded
    `breaks` between it and `t_dv`, and the model within half a frame of
    `t_dv`'s offset all the way to it -- no step between, not even one that
    comes back. Such a point settles what the picture check a second either
    side could not."""
    here = offset_for_dv(alignment, sign, t_dv)
    model = dv_timeline_points(alignment, sign)
    for p in alignment.get("offset_points") or []:
        if not blink_trusted(p):
            continue
        try:
            secs, offset = float(p["secs"]), float(p["offset"])
        except (KeyError, TypeError, ValueError):
            continue
        dv = secs - offset if sign > 0 else secs
        if abs(dv - t_dv) > BLINK_REACH or abs(offset - here) >= 0.5 / fps:
            continue
        if any(a < max(dv, t_dv) and b > min(dv, t_dv) for a, b in breaks):
            continue                                  # a recorded break between: the other scene
        # The same stretch: the model stays within half a frame of here all
        # the way to the blink, so no step lies between (not even one that
        # comes back).
        lo, hi = min(dv, t_dv), max(dv, t_dv)
        if all(abs(o - here) < 0.5 / fps for d, o in model if lo < d < hi):
            return True
    return False


def alignment_check(dv: str, dvd: str, t_dv: float, t_dvd: float, fps: float,
                    min_corr: float) -> tuple[str, str, tuple[str, ...]]:
    """Is the mapped moment on the DVD really the DV's moment? One second
    before and one second after the event (so the defect itself does not
    decide it), the DV frame is correlated with the DVD frames within three
    frames of the mapped time -- the drift model's slack -- and with DVD
    frames two seconds away as a control. Each side is judged on its own: a
    strong match is accepted outright, a moderate one must beat its control,
    which unrelated pictures at a recording break the model does not know
    about fail to do. Each side is reported, because a break on one side of
    the event would otherwise hide behind the match on the other: both
    holding is "ok", one holding is "partial" (the verdict stands on that
    side's evidence and says so), neither is "misaligned". Flat pictures (a
    blank, a black tape end) say nothing and are skipped, so a single side
    checked and holding is "ok" too.

    Returns ("ok" | "partial" | "misaligned" | "unchecked", note, held); the
    note gives each side's figures and, for ok, whether the match is strong
    (both sides at 0.9 or better) or moderate; `held` names the sides that
    held ("before", "after")."""
    def flat(t):
        m = sum(t) / len(t)
        return (sum((v - m) ** 2 for v in t) / len(t)) ** 0.5 < 3.0
    sides = []                       # (label, aligned, control, holds)
    for side, label in ((-1.0, "before"), (1.0, "after")):
        if t_dv + side < 0:
            continue                     # before the start: nothing to compare
        a = thumbnail(dv, t_dv + side, True, fps)
        if not a or flat(a):
            continue
        aligned = -1.0
        for k in range(-3, 4):
            t = t_dvd + side + k / fps
            b = thumbnail(dvd, t, False, fps) if t >= 0 else None
            if b and not flat(b):
                aligned = max(aligned, correlation(a, b))
        control = -1.0
        for far in (-2.0, 2.0):
            t = t_dvd + side + far
            b = thumbnail(dvd, t, False, fps) if t >= 0 else None   # past the end reads nothing
            if b and not flat(b):
                control = max(control, correlation(a, b))
        if aligned < 0:
            continue
        # A strong match is a match. The control matters only for a
        # moderate one: if frames 2 s away match just as well, the pictures
        # are not really corresponding -- unless the scene is static, in
        # which case a mislocated window would show the same picture anyway
        # and cannot mislead.
        holds = aligned >= min_corr and (aligned >= 0.9 or aligned >= control + 0.1)
        sides.append((label, aligned, control, holds))
    if not sides:
        return "unchecked", "alignment check: pictures beside the event are flat or unreadable", ()
    figures = ", ".join(f"{label} {aligned:.2f} (2 s away {control:.2f}{'' if holds else ', FAILS'})"
                        for label, aligned, control, holds in sides)
    held = tuple(label for label, _, _, holds in sides if holds)
    if not held:
        return "misaligned", f"alignment check: {figures}", held
    if len(held) < len(sides):
        return "partial", f"alignment check (holds {held[0]} the event only): {figures}", held
    strength = "strong" if all(aligned >= 0.9 for _, aligned, _, _ in sides) else "moderate"
    checked = "both sides" if len(sides) == 2 else f"{sides[0][0]} only"
    return "ok", f"alignment check ({strength}, {checked}): {figures}", held


def drawtext_escape(text: str) -> str:
    """Escape a label for ffmpeg's drawtext: ':' separates filter options and
    a bare '%' or quote would be expanded, so time codes need this."""
    return text.replace("\\", "\\\\").replace(":", "\\:").replace("'", "\\'").replace("%", "\\%")


def gray_frame(path: str, is_dv: bool, frame: int, secs: float, start_time: float, fps: float):
    """One frame as a (lines, 720) uint8 luma array -- 480 lines NTSC, 576
    PAL -- or None: raw DV by frame number, the DVD by the nearest absolute
    timestamp under -copyts."""
    import numpy as np
    if is_dv:
        out = b"".join(dv_frames(path, frame, 1, None, dv_bytes(path)))
    else:
        out = dvd_select(path, f"{secs + start_time - 0.5 / fps:.4f}", 1, None, fps)
    lines = len(out) // 720
    if lines < 480:
        return None
    return np.frombuffer(out[:720 * lines], dtype=np.uint8).reshape(lines, 720)


def png_from_gray(path: str, arr) -> bool:
    """Write a uint8 (h, w) array as a PNG (frame_access.write_image)."""
    return write_image(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray",
                        "-s", f"{arr.shape[1]}x{arr.shape[0]}", "-i", "-", "-frames:v", "1", path],
                       path, arr.tobytes())


# The banner across the top of every still: the action in large type on a
# colour of its own, so a folder of stills can be read at a glance. The word
# carries the meaning; the colour only speeds it up.
BANNERS = {
    "recapture": ("RECAPTURE", "0xB03030", "white"),      # DV only: this playback's alone
    "repair":    ("REPAIR",    "0xD0781E", "white"),      # on the tape, single field: fill it
    "inspect":   ("INSPECT",   "0xD8C400", "black"),      # undecided: look at both
    "accept":    ("ACCEPT",    "0x2E6DA4", "white"),      # on the tape, whole frame: nothing to do
    "dismiss":   ("DISMISS",   "0x6E6E6E", "white"),      # the same pictures on both: not a defect
    "minor":     ("MINOR",     "0x4E7A5A", "white"),      # on the top line, in the overscan: nothing to do
    "missed":    ("MISSED",    "0x7B3F9E", "white"),      # marked by hand, nothing detected: a miss or not a dropout
    "splice":    ("SPLICE",    "0x1F8A8A", "white"),      # DV only, and another capture is clean here: splice from it
}
BANNER_HEIGHT = 46
TILE_WIDTH_DEFAULT = 540    # whole-frame tiles: seven of them fill a 4K screen
STRIP_TILES = 7             # every whole-frame still is this many tiles wide, a shorter strip centred,
                            # so all stills are the same 16:9-ish shape and scale alike on a screen
PLACE_SEARCH = 6            # frames either side of the model's moment searched to place the DVD row by picture


def title_png(path: str, width: int, lines: list[str], banner: str | None = None,
              banner_note: str = "") -> bool:
    """A dark title strip of the given width carrying `lines` of text, read
    from a file so no character needs escaping for drawtext, under a banner
    naming the action (`banner`, a BANNERS key) with `banner_note` beside it."""
    import textwrap
    wrapped = [w for line in lines for w in (textwrap.wrap(line, max(40, width // 11)) or [""])]
    txt = path + ".txt"
    with open(txt, "w", encoding="utf-8") as fh:
        fh.write("\n".join(wrapped))
    band = BANNER_HEIGHT if banner in BANNERS else 0
    height = band + 14 + 26 * len(wrapped)
    vf = ""
    if band:
        word, colour, fg = BANNERS[banner]
        btxt = path + ".banner.txt"
        with open(btxt, "w", encoding="utf-8") as fh:
            fh.write(f"{word}     {banner_note}"[:max(20, width // 16)])
        vf = (f"drawbox=x=0:y=0:w=iw:h={band}:c={colour}:t=fill,"
              f"drawtext=textfile={shlex.quote(btxt)}:expansion=none:x=12:y=9:fontsize=28:fontcolor={fg},")
    try:
        return write_image(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
                            "-i", f"color=c=0x202020:s={width}x{height}:d=1", "-frames:v", "1", "-vf",
                            f"{vf}drawtext=textfile={shlex.quote(txt)}:expansion=none:x=10:y={band + 8}:"
                            f"fontsize=20:fontcolor=white:line_spacing=6", path], path)
    finally:
        os.remove(txt)
        if band:
            os.remove(btxt)


def no_frame_png(path: str, beside: str, other: str = "DVD") -> bool:
    """A tile the size of the DV tile `beside`, standing where the other
    transfer has no frame -- the moment lies before its first or after its
    last -- so the DV tile is still shown, and the gap is plain rather than a
    picture from another moment."""
    import numpy as np
    width, height = dimensions(beside)
    # Made from raw pixels of exactly that size: a lavfi colour source rounds
    # an odd height down by one, and the still could not be assembled.
    return write_image(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
                        "-s", f"{width}x{height}", "-i", "-", "-frames:v", "1", "-vf",
                        f"drawtext=text='no {drawtext_escape(other)} frame here':x=(w-tw)/2:y=(h-th)/2:"
                        f"fontsize={max(14, width // 18)}:fontcolor=0xB0B0B0", path], path,
                       np.full((height, width, 3), 0x30, dtype=np.uint8).tobytes())


def rebanner(path: str, banner: str, banner_note: str = "") -> bool:
    """Repaint the banner band at the top of a still written by title_png
    with another action and note, in place: the review may change an
    event's action after its stills were drawn (a donor decides a DV-only
    event), and the still must say what the findings say. A repaint that
    fails raises ReadFailed and leaves the still as it was, under its old
    banner: the caller must not list it as it stands."""
    if banner not in BANNERS:
        return False
    width = dimensions(path)[0]
    word, colour, fg = BANNERS[banner]
    btxt = path + ".banner.txt"
    with open(btxt, "w", encoding="utf-8") as fh:
        fh.write(f"{word}     {banner_note}"[:max(20, width // 16)])
    tmp = path + ".rebanner.png"
    try:
        written = write_image(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", path, "-vf",
                               f"drawbox=x=0:y=0:w=iw:h={BANNER_HEIGHT}:c={colour}:t=fill,"
                               f"drawtext=textfile={shlex.quote(btxt)}:expansion=none:x=12:y=9:fontsize=28:"
                               f"fontcolor={fg}", tmp], tmp)
    finally:
        os.remove(btxt)
    if written:
        os.replace(tmp, path)
    return written


def stack_pngs(out: str, tiles: list[str], horizontal: bool, width: int = 0) -> bool:
    """Stack PNGs side by side or top to bottom; with `width`, a horizontal
    stack narrower than that is centred on the dark background."""
    if not tiles:
        return False
    inputs = []
    for pth in tiles:
        inputs += ["-i", pth]
    if len(tiles) == 1:
        graph = "null"
    else:
        graph = "".join(f"[{i}]" for i in range(len(tiles))) + \
            f"{'hstack' if horizontal else 'vstack'}=inputs={len(tiles)}"
    if width and horizontal:
        graph += f",pad={width}:ih:(ow-iw)/2:0:color=0x202020"
    return write_image(["ffmpeg", "-nostdin", "-v", "error", "-y"] + inputs + ["-filter_complex", graph, out], out)


def rows_crop(rows: tuple[int, int], lines: int) -> tuple[int, int, int, int, int]:
    """(first damaged row, last, crop top, crop height, magnification) for
    the magnified-rows still of a picture `lines` high: the damaged rows
    and some of their surroundings, magnified by the size of the damage. An
    even top row and height: on the DVD's 4:2:0 picture an odd crop is
    rounded, and every tile must come out the same size."""
    r0, r1 = max(0, rows[0]), min(lines - 1, rows[1])
    span = r1 - r0 + 1
    mag = 4 if span <= 24 else 2 if span <= 120 else 1
    h = min(lines, max(48, span + 2 * (12 if mag == 4 else 20)) // 2 * 2)
    y0 = max(0, min(lines - h, ((r0 + r1) // 2 - h // 2) // 2 * 2))
    return r0, r1, y0, h, mag


MAX_EVENT_TILES = 5         # the event's own frames a still shows at most


def sample_event_frames(first: int, n: int, keep: int | None = None) -> list[int]:
    """The event frames a still shows: all of them up to MAX_EVENT_TILES,
    else that many spread evenly from the first to the last. `keep`, the
    frame that kept the event from the scene filter, is always among them,
    in place of the sample nearest it (never the first or last, which bound
    the event)."""
    if n <= MAX_EVENT_TILES:
        return list(range(first, first + n))
    frames = sorted({first + round(i * (n - 1) / (MAX_EVENT_TILES - 1)) for i in range(MAX_EVENT_TILES)})
    if keep is not None and first < keep < first + n - 1 and keep not in frames:
        nearest = min(frames[1:-1], key=lambda f: abs(f - keep))
        frames = sorted(set(frames) - {nearest} | {keep})
    return frames


def still_frames(ev_first: int, n_frames: int, dv_fps: float, anchors: dict | None = None,
                 keep_frame: int | None = None, context: int = 2) -> tuple[list[int], dict[int, float]]:
    """The DV frames an event's still shows in its strip, and across a break
    the DVD moment under each ({frame: DVD secs}, empty otherwise).

    Without break anchors: `context` frames either side of the event and
    its frames (a long event sampled, sample_event_frames). Across a break
    the drift model does not hold, so the strip is laid out from the
    anchors instead: the DV's last good picture, the frames between it and
    its first good picture, and that first good picture, over the DVD's own
    last good picture, its frames between (sampled at the same fractions,
    so column for column the two transfers are at the same relative moment,
    and at the same instant when the gaps are the same length) and its
    first good picture."""
    event_frames = sample_event_frames(ev_first, n_frames, keep_frame)
    frames = [f for f in ([ev_first - c for c in range(context, 0, -1)] + event_frames
                          + [ev_first + n_frames - 1 + c for c in range(1, context + 1)]) if f >= 0]
    if len(frames) > STRIP_TILES:          # a sampled long event: one context frame each side
        frames = [f for f in ([ev_first - 1] + event_frames + [ev_first + n_frames]) if f >= 0]
    dvd_at: dict[int, float] = {}
    if anchors:
        lg, fg = anchors["dv_last_good"], anchors["dv_first_good"]
        dl, df = anchors["dvd_last_good"], anchors["dvd_first_good"]
        dv_gap, dvd_gap = fg - lg - 1, round((df - dl) * dv_fps) - 1
        k = min(MAX_EVENT_TILES, max(dv_gap, 0))
        fractions = [i / (k - 1) if k > 1 else 0.5 for i in range(k)]
        dv_between = sorted({lg + 1 + round(x * (dv_gap - 1)) for x in fractions}) if dv_gap > 0 else []
        dvd_between = [dl + (1 + round(x * max(0, dvd_gap - 1))) / dv_fps for x in fractions[:len(dv_between)]] \
            if dvd_gap > 0 else [dl] * len(dv_between)
        frames = [lg] + dv_between + [fg]
        for f, t in zip(frames, [dl] + dvd_between + [df]):
            dvd_at[f] = t
    return frames, dvd_at


def shown_frame(dv: str, ev_first: int, n_frames: int, dv_fps: float, anchors: dict | None = None,
                keep_frame: int | None = None, context: int = 2) -> int:
    """The frame an event's still shows large, beside the DVD. Of the
    strip's event frames (still_frames, so across a break the frames the
    anchors lay out): the frame that kept the event (`keep_frame`) when it
    is among them; otherwise the one least like either good picture around
    the event (the last good frame before, the first good after). Damage
    matches neither; a clean frame of the old shot matches the first, a new
    shot after a break matches the second; and a burst that repeats the
    same garbage is not mistaken for steadiness. A strip with no event
    frame shows its middle one. A blink of the finding is centred on this
    frame, so it shows what the still did. Raises ReadFailed when the
    frames it compares cannot be read."""
    frames, _ = still_frames(ev_first, n_frames, dv_fps, anchors, keep_frame, context)
    in_event = [f for f in frames if 0 <= f - ev_first < n_frames]
    if not in_event:
        return frames[len(frames) // 2] if frames else ev_first
    if keep_frame in in_event:
        return keep_frame
    if len(in_event) == 1:
        return in_event[0]
    good = [anchors["dv_last_good"], anchors["dv_first_good"]] if anchors else [ev_first - 1, ev_first + n_frames]
    refs = [t[0] for t in (dv_thumbnails(dv, g, 1) for g in good) if len(t) == 1 and t[0].std() >= BREAK_FLAT]
    if not refs:
        return in_event[0]
    scores = []
    for f in in_event:
        t = dv_thumbnails(dv, f, 1)
        scores.append(max(correlation(list(r), list(t[0])) for r in refs) if len(t) == 1 else 1.0)
    return in_event[scores.index(min(scores))]


def shown_frame_or_none(dv: str, dv_secs: float, dv_fps: float, n_frames: int, anchors: dict | None,
                        keep_frame: int | None) -> int | None:
    """shown_frame for an event starting at `dv_secs`; None when its frames
    cannot be read -- recorded as unknown, never guessed (the still is not
    drawn either, and a blink falls back to the event's start)."""
    try:
        return shown_frame(dv, round(dv_secs * dv_fps), n_frames, dv_fps, anchors, keep_frame)
    except ReadFailed as exc:
        print(f"  [WARN] DV {hms(dv_secs)}: the frame its still shows could not be worked out: {exc}",
              file=sys.stderr)
        return None


def place_dvd_row(dv: str, dvd: str, frames: list[int], ev_first: int, n_frames: int, dvd_secs: float,
                  dvd_start: float, dv_fps: float) -> int:
    """How many frames a still's DVD row moves from the drift model's moment
    (`dvd_secs` for the event's first frame) to show the instants its DV row
    does: 0 -- the model stands -- unless the pictures prove otherwise.

    Each DV frame of the strip that is not flat is matched against the DVD
    frames within PLACE_SEARCH of where the model puts it, at PLACE_THUMB.
    It pins a move only where the match proves one place and no other: the
    same picture -- PLACE_SAME or better, as two transfers of one picture
    are -- PLACE_SHARP above both DVD frames beside it (both inside the
    search, so a match at its edge proves nothing), and no other DVD frame
    in the search within PLACE_SHARP of it (a picture repeated, or near
    enough, could be either). A frame that pins nothing decides nothing,
    which keeps out what fooled every average: a still shot, which looks the
    same a frame either way, and the DVD's own damage around the event,
    whose garbled frames match no DV frame. The row moves when the frames
    that pin a move all pin the same one; when they disagree, the model
    stands."""
    import numpy as np
    pins = set()
    for f in frames:
        ref = dv_thumbnails(dv, f, 1, PLACE_THUMB)
        if len(ref) != 1 or ref[0].std() < BREAK_FLAT:
            continue
        t_model = dvd_secs + (f - ev_first) / dv_fps
        start = max(0.0, t_model - PLACE_SEARCH / dv_fps)
        cand = dvd_thumbnails(dvd, start, 2 * PLACE_SEARCH + 1, dvd_start, dv_fps, PLACE_THUMB)
        if not len(cand):
            continue
        cr = corr_rows(cand, ref[0])
        centre = round((t_model - start) * dv_fps)
        # Only the frames within PLACE_SEARCH of the model's moment: near the
        # start of the file the request begins at 0 and runs further on.
        lo, hi = max(0, centre - PLACE_SEARCH), min(len(cr) - 1, centre + PLACE_SEARCH)
        if lo > hi:
            continue
        j = max(range(lo, hi + 1), key=lambda k: cr[k])
        if j - 1 < lo or j + 1 > hi:
            continue
        best = cr[j]
        rivals = [cr[k] for k in range(lo, hi + 1) if abs(k - j) > 1]
        if best >= PLACE_SAME and best - max(cr[j - 1], cr[j + 1]) >= PLACE_SHARP \
                and (not rivals or max(rivals) <= best - PLACE_SHARP):
            pins.add(j - centre)
    return pins.pop() if len(pins) == 1 else 0


def still_or_nothing(draw):
    """A still drawer (its first argument the folder it draws in) that
    reports a failed ffmpeg and returns no stills, leaving nothing behind:
    every file the call wrote in the folder -- its temporary tiles, and any
    still it finished before the failure -- is removed, so nothing is listed
    or reused and the next run draws the stills again."""
    import functools

    def listing(folder):
        try:
            return {e.name: e.stat().st_mtime_ns for e in os.scandir(folder) if e.is_file()}
        except OSError:
            return {}

    @functools.wraps(draw)
    def drawn(out_dir, *args, **kwargs):
        before = listing(out_dir)
        try:
            return draw(out_dir, *args, **kwargs)
        except ReadFailed as exc:
            for name, mtime in listing(out_dir).items():
                if before.get(name) != mtime:
                    os.remove(os.path.join(out_dir, name))
            print(f"  [WARN] still not drawn ({draw.__name__}): {exc}", file=sys.stderr)
            return []
    return drawn


@still_or_nothing
def write_stills(out_dir: str, index: int, kind: str, dv: str, dvd: str | None, dv_secs: float,
                 dvd_secs: float, dv_fps: float, dvd_start: float, n_frames: int,
                 rows: tuple[int, int] | None, title: list[str], context: int = 2,
                 anchors: dict | None = None, banner: str | None = None, banner_note: str = "",
                 tile_width: int = TILE_WIDTH_DEFAULT, other: str = "DVD",
                 keep_frame: int | None = None, hero_frame: int | None = None) -> list[str]:
    """Two PNGs per event, each headed by a title strip (`title` lines: the
    tape, the DVD, the event, the verdict, what to look for).

    <dv stem>_evNN_<type>_HHMMSS.png: the DV frames from `context` before
    the event to `context` after its last frame across the top (a long
    event sampled to five of its frames, the event frames marked <), the
    DVD frames at the aligned moments beneath, every tile labelled with
    its source, time and (DV) frame number.

    <dv stem>_evNN_<type>_HHMMSS_rows.png, when `rows` gives the damaged
    rows: those rows and their surroundings, magnified by the size of the
    damage (4x for a hairline, down to 1x for a band), DV frame above DVD
    frame for each moment, the damaged rows marked in red at both margins.
    For the event frames a field-disparity strip follows each picture --
    each row against the mean of its two neighbours from the other field,
    amplified -- which is the measurement the verdicts rest on: a dropout
    the DV's own compensator has hidden is a bright line there, and the
    DVD's strip at the same moment shows whether the tape carries it.

    The frame shown large is `hero_frame` when given -- a donor still shows
    the frame the finding's own still did -- else shown_frame's choice.

    DV frames are read by frame number; DVD frames by absolute timestamp
    (the nearest frame), so the labels are exact. With no DVD (`dvd` None)
    the stills show the DV alone. Returns the paths written."""
    import numpy as np
    os.makedirs(out_dir, exist_ok=True)
    # The picture's height: 480 lines NTSC, 576 PAL. Rows are the capture's
    # own, so every mark and crop is placed on that height.
    try:
        picture_lines = dimensions(dv)[1] or 480
    except (OSError, ValueError, SystemExit):
        picture_lines = 480
    # Named by tape, DV time and kind, so files from any run of any tape
    # sort into one timeline and never collide.
    stem = f"{os.path.splitext(os.path.basename(dv))[0]}_{hms(dv_secs).replace(':', '-')}_{kind}"
    ev_first = round(dv_secs * dv_fps)
    # A long event is sampled; the frame numbers on the labels make the
    # gaps explicit.
    frames, dvd_at = still_frames(ev_first, n_frames, dv_fps, anchors, keep_frame, context)
    # Without break anchors the DVD row is placed by picture (place_dvd_row)
    # and moves as a whole, so the two rows show the same instants where the
    # drift model is a frame or two off.
    placed = 0
    if dvd is not None and not anchors and frames:
        placed = place_dvd_row(dv, dvd, frames, ev_first, n_frames, dvd_secs, dvd_start, dv_fps)
        dvd_secs += placed / dv_fps
    temp: list[str] = []
    written: list[str] = []

    def dvd_time(f: int) -> float:
        return dvd_at.get(f, dvd_secs + (f - ev_first) / dv_fps)

    def dv_label(f: int) -> str:
        tag = " <" if 0 <= f - ev_first < n_frames else ""
        if anchors and f == anchors["dv_last_good"]:
            tag = " last good"
        elif anchors and f == anchors["dv_first_good"]:
            tag = " first good"
        return f"DV {hms(f / dv_fps)} f{f}{tag}"

    def hero_label(f: int) -> str:
        return dv_label(f) + (" worst of the event" if n_frames > 1 else "")

    def dv_tile(f: int, vf: str, path: str) -> Tile:
        return Tile(path, dv, True, f, 0.0, 0.0, dv_fps, vf, dv_bytes(dv))

    def dvd_tile(t: float, vf: str, path: str) -> Tile:
        return Tile(path, dvd, False, 0, t, dvd_start, dv_fps, vf)

    # 1. Whole frames: DV row over DVD row, tiles separated by grey bars,
    # the labels at the bottom when the damage is near the top of the frame,
    # and on every tile a red marker at both margins beside the damaged rows.
    w = max(180, tile_width) // 2 * 2
    th = w * 2 // 3
    label_y = "h-th-4" if rows is not None and rows[0] < 48 else "4"
    style = f"x=4:y={label_y}:fontsize={max(12, w // 26)}:fontcolor=yellow:box=1:boxcolor=black@0.6"
    mark = ""
    if rows is not None:
        y0 = rows[0] * th // picture_lines
        mh = max(6, (rows[1] - rows[0] + 1) * th // picture_lines)
        mark = f",drawbox=x=0:y={y0}:w=8:h={mh}:c=red:t=fill,drawbox=x={w - 8}:y={y0}:w=8:h={mh}:c=red:t=fill"
    gap_col = os.path.join(out_dir, f".{stem}_gapc.png")
    temp.append(gap_col)
    png_from_gray(gap_col, np.full((th, 8), 0x60, dtype=np.uint8))
    dv_tiles, dvd_tiles = [], []
    specs, pairs = [], []
    for k, f in enumerate(frames):
        a = os.path.join(out_dir, f".{stem}_dv{k}.png")
        b = os.path.join(out_dir, f".{stem}_dvd{k}.png")
        temp += [a, b]
        specs.append(dv_tile(f, f"scale={w}:{th},drawtext=text='{drawtext_escape(dv_label(f))}':{style}{mark}", a))
        if dvd is not None:
            dl = f"{other} " + hms(dvd_time(f)) + (" last good" if anchors and f == anchors["dv_last_good"]
                                               else " first good" if anchors and f == anchors["dv_first_good"] else "")
            specs.append(dvd_tile(dvd_time(f), f"scale={w}:{th},drawtext=text='{drawtext_escape(dl)}':{style}{mark}", b))
        pairs.append((a, b))
    render_tiles(specs)
    for a, b in pairs:
        if dvd is None:
            if os.path.exists(a):
                dv_tiles += [a, gap_col]
        elif os.path.exists(a) and (os.path.exists(b) or no_frame_png(b, a, other)):
            dv_tiles += [a, gap_col]
            dvd_tiles += [b, gap_col]
    if dv_tiles and os.path.exists(gap_col):
        top, bot = os.path.join(out_dir, f".{stem}_top.png"), os.path.join(out_dir, f".{stem}_bot.png")
        ttl = os.path.join(out_dir, f".{stem}_title.png")
        gap_row = os.path.join(out_dir, f".{stem}_gapr.png")
        temp += [top, bot, ttl, gap_row]
        width = (w + 8) * STRIP_TILES - 8
        png_from_gray(gap_row, np.full((8, width), 0x60, dtype=np.uint8))
        out = os.path.join(out_dir, stem + ".png")
        lines = list(title)
        if anchors and anchors.get("dv_map") is not None:
            def squeeze(m: str) -> str:      # a long gap shown at every nth frame
                step = max(1, -(-len(m) // 120))
                return m[::step] + (f"  (every {step}th frame)" if step > 1 else "")
            lines.append("Frame by frame between the good pictures, a = like the one before, b = like the one after, "
                         "X = like neither, k black, g grey, h held:")
            lines.append(f"DV   {squeeze(anchors['dv_map'])}")
            lines.append(f"DVD  {squeeze(anchors['dvd_map'])}")
        if placed:
            lines.append(f"The DVD row is placed by picture, {placed:+d} frame(s) from the drift model's moment")
        if rows is not None:
            lines.append(f"Red marks at the margins: rows {rows[0]}-{rows[1]}, the damaged lines")
        # The event frame large, DV beside DVD, above the context strip: the
        # strip places the moment, the pair is where the defect is judged.
        hero_w = (width - 8) // 4 * 2
        hero_h = hero_w * 2 // 3
        hstyle = f"x=8:y={'h-th-8' if rows is not None and rows[0] < 48 else '8'}:fontsize={max(18, hero_w // 40)}:" \
                 f"fontcolor=yellow:box=1:boxcolor=black@0.6"
        hmark = ""
        if rows is not None:
            y0 = rows[0] * hero_h // picture_lines
            mh = max(8, (rows[1] - rows[0] + 1) * hero_h // picture_lines)
            hmark = (f",drawbox=x=0:y={y0}:w=12:h={mh}:c=red:t=fill,"
                     f"drawbox=x={hero_w - 12}:y={y0}:w=12:h={mh}:c=red:t=fill")
        # The large pair shows the event's worst frame among the strip's
        # tiles: the one least like either good picture around the event
        # (the last good frame before, the first good after). Damage
        # matches neither; a clean frame of the old shot matches the
        # first, a new shot after a break matches the second; and a burst
        # that repeats the same garbage is not mistaken for steadiness.
        hero_f = hero_frame if hero_frame is not None else \
            shown_frame(dv, ev_first, n_frames, dv_fps, anchors, keep_frame, context)
        ha, hb = os.path.join(out_dir, f".{stem}_hdv.png"), os.path.join(out_dir, f".{stem}_hdvd.png")
        hgap, hero = os.path.join(out_dir, f".{stem}_hgap.png"), os.path.join(out_dir, f".{stem}_hero.png")
        temp += [ha, hb, hgap, hero]
        png_from_gray(hgap, np.full((hero_h, width - 2 * hero_w), 0x60, dtype=np.uint8))
        hero_specs = [dv_tile(hero_f, f"scale={hero_w}:{hero_h},drawtext=text='{drawtext_escape(hero_label(hero_f))}':{hstyle}{hmark}", ha)]
        if dvd is not None:
            hero_specs.append(dvd_tile(dvd_time(hero_f), f"scale={hero_w}:{hero_h},"
                                       f"drawtext=text='{drawtext_escape(other + ' ' + hms(dvd_time(hero_f)))}':{hstyle}{hmark}", hb))
        render_tiles(hero_specs)
        if dvd is None:
            # The event frame large on its own, centred.
            hero_ok = os.path.exists(ha)
            hero_node = ("h", [ha], width)
        else:
            hero_ok = os.path.exists(ha) and (os.path.exists(hb) or no_frame_png(hb, ha, other))
            hero_node = ("h", [ha, hgap, hb])
        rows_below = [gap_row, ("h", dvd_tiles[:-1], width)] if dvd is not None else []
        if (title_png(ttl, width, lines, banner, banner_note)
                and compose_png(out, ("v", [ttl] + ([hero_node, gap_row] if hero_ok else [])
                                      + [("h", dv_tiles[:-1], width)] + rows_below))):
            written.append(out)

    # 2. The damaged rows, magnified, with the disparity strips.
    if rows is not None:
        r0, r1, y0, h, mag = rows_crop(rows, picture_lines)
        span = r1 - r0 + 1
        tw = 720 * mag
        mark = (f"drawbox=x=0:y={(r0 - y0) * mag}:w=10:h={span * mag}:c=red:t=fill,"
                f"drawbox=x={tw - 10}:y={(r0 - y0) * mag}:w=10:h={span * mag}:c=red:t=fill")
        crop = f"crop=720:{h}:0:{y0},scale={tw}:-1:flags=neighbor,{mark}"
        # The label goes at the bottom when the damaged rows are near the
        # top of the crop, so it never covers them.
        label_y = "h-th-4" if (r0 - y0) * mag < 30 else "4"
        zstyle = f"x=14:y={label_y}:fontsize=18:fontcolor=yellow:box=1:boxcolor=black@0.6"
        # A grey bar between tiles: a defect on the first or last row of a
        # tile would otherwise merge into its neighbour's edge.
        gap = os.path.join(out_dir, f".{stem}_gap.png")
        temp.append(gap)
        png_from_gray(gap, np.full((8, tw), 0x60, dtype=np.uint8))
        tiles = []
        specs = []
        for k, f in enumerate(frames):
            a = os.path.join(out_dir, f".{stem}_zdv{k}.png")
            b = os.path.join(out_dir, f".{stem}_zdvd{k}.png")
            temp += [a, b]
            t = dvd_time(f)
            specs.append(dv_tile(f, f"{crop},drawtext=text='{drawtext_escape(dv_label(f))}':{zstyle}", a))
            if dvd is not None:
                specs.append(dvd_tile(t, f"{crop},drawtext=text='{drawtext_escape(other + ' ' + hms(t))}':{zstyle}", b))
        render_tiles(specs)
        for k, f in enumerate(frames):
            a = os.path.join(out_dir, f".{stem}_zdv{k}.png")
            b = os.path.join(out_dir, f".{stem}_zdvd{k}.png")
            t = dvd_time(f)
            if not (os.path.exists(a) and (dvd is None or os.path.exists(b))):
                continue
            tiles += [a, gap]
            if 0 <= f - ev_first < n_frames:
                tiles += [strip := os.path.join(out_dir, f".{stem}_sdv{k}.png"), gap]
                temp.append(strip)
                g = gray_frame(dv, True, f, 0.0, 0.0, dv_fps)
                gp = gray_frame(dv, True, f - 1, 0.0, 0.0, dv_fps) if f > 0 else None
                if g is None or not strip_png(strip, disparity_strip(g, y0, h, mag, r0, r1, gp),
                                              f"MEASUREMENT, not a picture: what changed in DV f{f}'s field "
                                              f"disparity since the frame before -- a dropout is a bright line across"):
                    del tiles[-2:]
            if dvd is None:
                continue
            tiles += [b, gap]
            if 0 <= f - ev_first < n_frames:
                tiles += [strip := os.path.join(out_dir, f".{stem}_sdvd{k}.png"), gap]
                temp.append(strip)
                g = gray_frame(dvd, False, 0, t, dvd_start, dv_fps)
                gp = gray_frame(dvd, False, 0, t - 1 / dv_fps, dvd_start, dv_fps) if t > 1 / dv_fps else None
                if g is None or not strip_png(strip, disparity_strip(g, y0, h, mag, r0, r1, gp),
                                              f"MEASUREMENT, not a picture: what changed in {other} {hms(t)}'s field "
                                              f"disparity since the frame before -- the same line here means the tape has it"):
                    del tiles[-2:]
        if tiles and os.path.exists(gap):
            ttl = os.path.join(out_dir, f".{stem}_ztitle.png")
            body = os.path.join(out_dir, f".{stem}_zbody.png")
            temp += [ttl, body]
            out_r = os.path.join(out_dir, stem + "_rows.png")
            edge = (" On the top line the compensator has nothing to fill from, so a dropout there stays dark."
                    if r0 == 0 else "")
            lines = title + [f"Rows {y0}-{y0 + h - 1} at {mag}x, damaged rows {r0}-{r1} marked red at both margins: "
                             f"look between the marks for a line unlike the lines above and below it. The amber band "
                             f"under each event frame is a measurement, not a picture: what changed in that frame's field "
                             f"disparity since the frame before, amplified, where a dropout is a bright line across even "
                             f"if the picture shows nothing (the picture's own edges are in both frames and cancel).{edge}"]
            if (title_png(ttl, tw, lines, banner, banner_note)
                    and compose_png(out_r, ("v", [ttl, ("v", tiles)]))):
                written.append(out_r)
    for pth in temp:
        if os.path.exists(pth):
            os.remove(pth)
    return written


def field_disparity(gray):
    """Each row of a luma frame against the mean of its two neighbours,
    which belong to the other field."""
    import numpy as np
    x = gray.astype(np.int16)
    d = np.zeros_like(x)
    d[1:-1] = np.abs(x[1:-1] - (x[:-2] + x[2:]) // 2)
    return d


def disparity_strip(gray, y0: int, h: int, mag: int, r0: int, r1: int, prev=None):
    """Rows y0..y0+h-1 of a luma frame's field disparity, amplified,
    magnified `mag` times with the damaged rows r0..r1 marked at the
    margins. With `prev`, the frame before, the strip is the change in
    disparity from that frame: the picture's own horizontal edges (a
    venetian blind, a fence rail) are in both frames and cancel, while a
    dropout is in this frame only and stays bright. Returned as an amber
    RGB image, so it cannot be taken for a picture."""
    import numpy as np
    d = field_disparity(gray)
    if prev is not None:
        d = np.abs(d - field_disparity(prev))
    v = np.clip(d[y0:y0 + h] * 4, 0, 255).astype(np.uint8)
    v = np.repeat(np.repeat(v, mag, axis=0), mag, axis=1)
    lo, hi = (r0 - y0) * mag, (r1 - y0 + 1) * mag
    if 0 <= lo < hi <= v.shape[0]:
        v[lo:hi, :10] = 255
        v[lo:hi, -10:] = 255
    rgb = np.stack([v, (v * 0.72).astype(np.uint8), (v * 0.15).astype(np.uint8)], axis=2)
    rgb[:2, :] = rgb[-2:, :] = (255, 184, 38)                    # a thin amber frame
    return rgb


def strip_png(path: str, rgb, label: str) -> bool:
    """Write a disparity strip as a PNG carrying `label` in its top-left
    corner, so the band explains itself where it sits."""
    return write_image(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
                        "-s", f"{rgb.shape[1]}x{rgb.shape[0]}", "-i", "-", "-frames:v", "1", "-vf",
                        f"drawtext=text='{drawtext_escape(label)}':x=14:y=4:fontsize=18:fontcolor=0xFFB826:"
                        f"box=1:boxcolor=black@0.7", path], path, rgb.tobytes())


@still_or_nothing
def write_mark_still(out_dir: str, stem: str, sources: list[tuple[str, str, float, bool, float]],
                     title: list[str], banner: str, banner_note: str,
                     width: int = (TILE_WIDTH_DEFAULT + 8) * STRIP_TILES - 8, reach: int = 2) -> list[str]:
    """The still for a hand-marked moment the detector did not answer: for
    each source -- (label, path, seconds at the mark, is raw DV, start
    time) -- the frames from `reach` before the mark to `reach` after, side
    by side at about native size with the marked frame outlined in red,
    one row per source. A mark made frame by frame is the frame, so this
    is where what was seen must be."""
    import numpy as np
    os.makedirs(out_dir, exist_ok=True)
    n = 2 * reach + 1
    w = (width - 8 * (n - 1)) // n // 2 * 2
    h = w * 2 // 3
    style = f"x=6:y=6:fontsize={max(16, w // 34)}:fontcolor=yellow:box=1:boxcolor=black@0.6"
    outline = ",drawbox=x=0:y=0:w=iw:h=ih:c=red:t=8"
    temp: list[str] = []
    gap = os.path.join(out_dir, f".{stem}_gap.png")
    gap_row = os.path.join(out_dir, f".{stem}_gapr.png")
    temp += [gap, gap_row]
    png_from_gray(gap, np.full((h, 8), 0x60, dtype=np.uint8))
    png_from_gray(gap_row, np.full((8, width), 0x60, dtype=np.uint8))
    rows = []
    for si, (label, path, secs, is_dv, start_time) in enumerate(sources):
        fps = 30000 / 1001
        f_mark = round(secs * fps)
        tiles = []
        specs, made = [], []
        for k in range(-reach, reach + 1):
            f = f_mark + k
            if f < 0:
                continue
            t = secs + k / fps
            tile = os.path.join(out_dir, f".{stem}_s{si}_{k + reach}.png")
            temp.append(tile)
            text = drawtext_escape(f"{label} {hms(t)}" + (f" f{f}" if is_dv else "") + (" MARK" if k == 0 else ""))
            mark = outline if k == 0 else ""
            specs.append(Tile(tile, path, is_dv, f, t, start_time, fps, f"scale={w}:{h},drawtext=text='{text}':{style}{mark}",
                              dv_bytes(path) if is_dv else 120000))
            made.append(tile)
        render_tiles(specs)
        for tile in made:
            if os.path.exists(tile):
                tiles += [tile, gap]
        if tiles:
            rows += [("h", tiles[:-1], width), gap_row]
    written = []
    if rows:
        ttl = os.path.join(out_dir, f".{stem}_title.png")
        temp.append(ttl)
        out = os.path.join(out_dir, stem + ".png")
        if title_png(ttl, width, title, banner, banner_note) and compose_png(out, ("v", [ttl] + rows[:-1])):
            written.append(out)
    for pth in temp:
        if os.path.exists(pth):
            os.remove(pth)
    return written


def decode_gray_window(path: str, start: float, duration: float):
    """Grey frames of a window with each frame's absolute pts, from one ffmpeg
    run (showinfo on stderr, raw frames on stdout), so the two stay aligned."""
    import numpy as np
    cmd = ["ffmpeg", "-nostdin", "-v", "info", "-ss", f"{start:.3f}", "-copyts", "-i", path,
           "-frames:v", str(int(duration * 30) + 2), "-an", "-vf", "showinfo",
           "-pix_fmt", "gray", "-f", "rawvideo", "-"]
    proc = decode(cmd, path)
    w, h = dimensions(path)
    n = len(proc.stdout) // (w * h)
    frames = np.frombuffer(proc.stdout[:n * w * h], dtype=np.uint8).reshape(n, h, w)
    pts = [float(m) for m in __import__("re").findall(r"pts_time:\s*(-?[0-9.]+)", proc.stderr.decode("utf-8", "replace"))]
    return frames, pts[:n]


def dv_timeline_points(alignment: dict, sign: int) -> list[tuple[float, float]]:
    """The alignment's offset points as (dv_secs, offset). A point's `secs`
    is the left file's time and offset = left - right, so with the DVD on
    the left the DV time of a point is secs - offset; with the DV on the
    left it is secs itself."""
    pts = []
    for p in alignment.get("offset_points") or []:
        if "secs" in p and "offset" in p:
            secs, off = float(p["secs"]), float(p["offset"])
            pts.append((secs - off if sign > 0 else secs, off))
    return sorted(pts)


def offset_for_dv(alignment: dict, sign: int, t_dv: float) -> float:
    """The drift model's offset at DV time t_dv, interpolated between the
    points on the DV timeline (the scalar offset with fewer than two)."""
    pts = dv_timeline_points(alignment, sign)
    if len(pts) < 2:
        return float(alignment.get("offset", 0.0))
    if t_dv <= pts[0][0]:
        return pts[0][1]
    if t_dv >= pts[-1][0]:
        return pts[-1][1]
    for (s0, o0), (s1, o1) in zip(pts, pts[1:]):
        if s0 <= t_dv <= s1:
            return o0 + (t_dv - s0) / (s1 - s0) * (o1 - o0) if s1 != s0 else o0
    return pts[-1][1]


def same_moment(a: dict, b: dict, fps: float) -> bool:
    """The same landmark measured twice: within half a second of each other
    in the left file and within a frame in offset. A rebuild measures a break
    or a defect again from scratch and lands a few milliseconds away, so an
    exact comparison would take a declined point for a new one."""
    try:
        return (abs(float(a["secs"]) - float(b["secs"])) <= 0.5
                and abs(float(a["offset"]) - float(b["offset"])) <= 1.0 / fps)
    except (KeyError, TypeError, ValueError):
        return False


def load_declined(path: str) -> tuple[dict | None, str]:
    """(a pair's decline record, why it could not be read). A missing file is
    (None, "") -- nothing declined yet, which is not a complaint.

    The file is meant to be edited by hand -- deleting an entry is how a
    decline is reconsidered -- so it can come back as anything a person can
    type, not only as broken JSON: a list where an object belongs, a
    "points" key holding a string, an entry that is a number. The shape is
    checked once, here, so every reader and the writer agree on what counts
    as a record."""
    if not os.path.isfile(path):
        return None, ""
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        return None, str(exc)
    if not isinstance(data, dict):
        return None, f"a decline record is an object, this is {type(data).__name__}"
    points = data.get("points", [])
    if points is None:
        points = []
    if not isinstance(points, list) or not all(isinstance(r, dict) for r in points):
        return None, '"points" is not a list of objects'
    # An entry whose point cannot be read would match nothing, and the
    # decline it records would be dropped without a word.
    for n, r in enumerate(points, 1):
        point = r.get("point", r)
        try:
            ok = isinstance(point, dict) and all(
                math.isfinite(float(point[k])) and not isinstance(point[k], bool) for k in ("secs", "offset"))
        except (KeyError, TypeError, ValueError):
            ok = False
        if not ok:
            return None, f"entry {n} has no point with numeric secs and offset"
    return data, ""


def match_was_declined(match: dict, t_dv: float, dvd_mapped: float, sign: int, fps: float,
                       declined: list[dict]) -> bool:
    """Whether the DVD defect an event matched sits at an offset a reviewer
    declined. The match proposes that offset as an alignment point; a
    reviewer who declined it looked at the stills and did not see the same
    moment there. A nearby defect of the same kind on the DVD is then no
    evidence that this one is the tape's, and the verdict it settled cannot
    stand."""
    if not match or match.get("offset_frames") is None or not declined:
        return False
    dvd = dvd_mapped + match["offset_frames"] / fps
    implied = {"secs": dvd if sign > 0 else t_dv, "offset": sign * (dvd - t_dv)}
    return any(same_moment(implied, d, fps) for d in declined)


def alignment_with_anchors(alignment: dict, sign: int, results: list[dict], fps: float,
                           declined: list[dict] = ()) -> tuple[dict, list[dict]]:
    """A copy of the alignment with points added at the unambiguous anchors
    of each real break whose offset the model misses by more than two
    frames on either side: the DVD recorder mutes and resumes on its own
    terms at a recording break, so the offset steps there, which points a
    minute apart interpolate straight across. Both anchors go in, the one
    the model already agrees with too, so that the step is a step between
    them and not a ramp from the corrected side back to the model's next
    point. A point's secs is the left file's time and its offset
    left - right, as blink_compare writes them. Returns (alignment, points
    added). A point a reviewer declined (`declined`, matched by
    same_moment) is neither added nor proposed: the model stays as the
    reviewer left it there."""
    import copy
    from datetime import datetime, timezone
    out = copy.deepcopy(alignment)
    pts = out.setdefault("offset_points", [])
    added = []
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for r in results:
        b = r.get("break")
        # Only a real break (flat frames on the DV) steps the offset; an
        # anchor beside ordinary footage is a correlation match that can
        # sit a frame or two off and would add noise, not knowledge.
        if not b or b["dv_between_flat"] < BREAK_MIN_FLAT:
            continue
        sides = []
        for key, dv_f, dvd_t, ok in (("offset_before", b["dv_last_good"], b["dvd_last_good"], b["unambiguous_before"]),
                                     ("offset_after", b["dv_first_good"], b["dvd_first_good"], b["unambiguous_after"])):
            if not ok:
                continue
            t_dv = dv_f / fps
            measured = sign * b[key]                 # left - right
            sides.append((key, t_dv, dvd_t, measured, offset_for_dv(out, sign, t_dv)))
        if not any(abs(measured - model) > 2.0 / fps for _, _, _, measured, model in sides):
            continue
        # The break's two anchors can be a few frames apart (the recorder
        # muted briefly, or not at all); only a point already there, from
        # an earlier run or a blink comparison, stands in for an anchor.
        present = list(pts)
        for key, t_dv, dvd_t, measured, model in sides:
            secs = dvd_t if sign > 0 else t_dv       # the left file's time
            if any(abs(float(p.get("secs", -1e9)) - secs) < 0.1 for p in present):
                continue
            point = {"secs": round(secs, 6), "offset": round(measured, 6), "saved_at": stamp,
                     "saved_by": f"{ANCHOR_SOURCE} {__version__} break anchor, event #{r['index']}"}
            if any(same_moment(point, d, fps) for d in declined):
                continue
            pts.append(point)
            added.append({"event": r["index"], "dv_secs": t_dv, "dvd_secs": dvd_t, "offset": measured,
                          "model": model, "which": "before" if key == "offset_before" else "after",
                          "point": point})
    # A defect the DVD carries is a landmark of the same kind as a break's
    # good pictures, and a better one where the footage either side is too
    # alike to place by correlation: a torn frame resembles nothing else.
    # Only an unambiguous match counts -- on a tape with a fault every few
    # seconds the strongest signature within the search window is often a
    # different fault, and its distance would be recorded as the offset.
    for r in results:
        m = r.get("match")
        # Only a match that settled the verdict is a landmark: where the rule
        # could not conclude the DVD shows the defect, what it found may be
        # the picture moving in both transfers, and its position would be
        # recorded as the offset between them.
        # A line event on the picture's own edge never gets here: the scene
        # filter set it aside (representatives), so its match -- which can
        # sit frames off on something that looks the same frame after frame
        # -- proposes nothing.
        if not m or not m.get("unique") or r.get("alignment") != "ok" or r.get("verdict") != "on DVD":
            continue
        t_dv, dvd_t = float(r["dv_secs"]), float(m["dvd_secs"])
        measured = sign * (dvd_t - t_dv)
        model = offset_for_dv(out, sign, t_dv)
        if abs(measured - model) <= MATCH_ANCHOR_FRAMES / fps:
            continue                      # the model already agrees: nothing to add
        secs = dvd_t if sign > 0 else t_dv
        if any(abs(float(p.get("secs", -1e9)) - secs) < 0.1 for p in pts):
            continue
        point = {"secs": round(secs, 6), "offset": round(measured, 6), "saved_at": stamp,
                 "saved_by": f"{ANCHOR_SOURCE} {__version__} defect anchor, event #{r['index']}"}
        if any(same_moment(point, d, fps) for d in declined):
            continue
        pts.append(point)
        added.append({"event": r["index"], "dv_secs": t_dv, "dvd_secs": dvd_t, "offset": measured,
                      "model": model, "which": "defect", "point": point})
    pts.sort(key=lambda p: float(p.get("secs", 0)))
    return out, added


MATCH_ANCHOR_FRAMES = 2     # a matched defect this far from the model becomes a point in the alignment
MATCH_MARGIN = 0.85         # another candidate scoring this share of the best makes the match ambiguous
MATCH_REACH = 2             # ...unless it is within this many frames of it, where it is the same defect


def match_is_unique(cands: list[tuple], chosen: tuple, frame_at: int) -> bool:
    """Whether the chosen candidate is the only thing of its kind in the
    window: nothing else, more than MATCH_REACH frames away, comes within
    MATCH_MARGIN of its score.

    A match is only a landmark if there is one of it. Where a tape carries a
    defect every few seconds, the strongest signature within a fifth of a
    second is often a different defect, and taking its position for the
    alignment's would record the distance between two unrelated faults as
    the offset between the transfers. The break anchors have always been
    held to this test (`unique`); a matched defect has not been."""
    best = chosen[0]
    if best <= 0:
        return False
    return not any(c[0] >= MATCH_MARGIN * best and abs(c[frame_at] - chosen[frame_at]) > MATCH_REACH
                   for c in cands if c is not chosen)


def pick_candidate(cands: list[tuple], passes) -> tuple[bool, tuple]:
    """The candidate to report from a searched region: the one that meets
    every threshold (`passes`) with the largest first element, if any does,
    else the one with the largest first element overall. Ranking by the
    first element alone would let a faint candidate with a high ratio hide a
    strong one that passes. Returns (passed, candidate)."""
    passing = [c for c in cands if passes(c)]
    if passing:
        return True, max(passing, key=lambda c: c[0])
    return False, max(cands, key=lambda c: c[0])


def compensator_fill(frames, lo: int, hi: int, rows: tuple[int, int], reach: int, a):
    """The strongest line among `rows` (frame rows, both parities, widened by
    --dvd-line-rows pairs) in the frames within `reach` of the middle of
    lo..hi that a dropout compensator filled: a run of DVD_COPY_MIN_RUN px
    where the line is the same field's line above it copied
    (DVD_COPY_RATIO), unlike both lines beside it (DVD_COPY_FLOOR), while
    the same-field lines above and below it sit quietly among their own
    neighbours (DVD_COPY_ISOLATION). Returns (row, x0, width, copy diff,
    beside diff, frame offset from the mapped time) or None."""
    import numpy as np
    centre = (lo + hi) // 2
    h = frames.shape[1] - 8
    r0 = max(3, 2 * (rows[0] // 2 - a.dvd_line_rows))
    r1 = min(h - 4, 2 * (rows[1] // 2 + a.dvd_line_rows) + 1)
    box = np.ones(DVD_COPY_BOX) / DVD_COPY_BOX
    best = None
    # Nearest the mapped time first, so equal runs resolve to it.
    for f in sorted(range(max(lo, centre - reach), min(hi, centre + reach) + 1), key=lambda f: (abs(f - centre), f)):
        y = frames[f].astype(np.int16)

        def beside(r):
            return np.minimum(np.abs(y[r] - y[r - 1]), np.abs(y[r] - y[r + 1])).astype(float)
        for r in range(r0, r1 + 1):
            up, be = np.abs(y[r] - y[r - 2]).astype(float), beside(r)
            nb = np.maximum(beside(r - 2), beside(r + 2))
            up_s, be_s, nb_s = (np.convolve(v, box, mode="same") for v in (up, be, nb))
            mask = (be_s >= DVD_COPY_FLOOR) & (up_s <= DVD_COPY_RATIO * be_s) & (nb_s <= DVD_COPY_ISOLATION * be_s)
            edges = np.flatnonzero(np.diff(np.concatenate(([0], mask.astype(np.int8), [0]))))
            for x0, x1 in zip(edges[::2], edges[1::2]):
                n = int(x1 - x0)
                if n >= DVD_COPY_MIN_RUN and (best is None or n > best[2]):
                    best = (r, int(x0), n, float(up[x0:x1].mean()), float(be[x0:x1].mean()), f - centre)
    return best


def band_rows_of(hot_band: int, n_bands: int, height: int,
                 crop_bottom: int | None = None) -> tuple[int, int]:
    """The rows a row-band detector's band covers on a picture this tall.

    The detector counts bands rather than rows so that a capture of another
    height reads the same; this turns the count back into rows, for the marks
    on a still and for the report. It must lay them out exactly as the
    measurement did: from the top, each band the same whole number of lines
    over the height that was measured -- the bottom `crop_bottom` lines are
    head-switching noise and are left out of it -- which leaves the last few
    lines of the picture in no band at all. Spreading the bands over the
    whole height instead would walk the marks down the picture, by nine rows
    in the bottom band of a 480-line capture, and point the reviewer at rows
    nothing was measured on."""
    n_bands = max(int(n_bands), 1)
    hot_band = min(max(int(hot_band), 0), n_bands - 1)
    crop = dd.ROW_CROP_BOTTOM_DEFAULT if crop_bottom is None else max(0, int(crop_bottom))
    band_h = max(1, (max(int(height), 1) - crop) // n_bands)
    first = hot_band * band_h
    last = min(max(int(height), 1) - 1, first + band_h - 1)
    return first, max(last, first)


def band_lift(disp, lo: int, hi: int, rows: tuple[int, int]):
    """The DV's damaged rows taken together on the DVD: their median
    disparity at its strongest frame within lo..hi, against the band's own
    level across the window and against its level in the frames just
    outside the event. Returns (level, temporal ratio, local contrast,
    frame offset from the middle of lo..hi), or None when the rows fall
    outside the picture.

    Damage a band wide is missed by both other rules -- no single line
    stands out of the frame's other lines, and the band is too narrow to
    lift the frame's own median -- so it is measured as a band. The local
    contrast is what tells it from interlaced motion: a moving object
    combs its band for as long as it moves, a dropout is gone by the next
    frame."""
    import numpy as np
    b0, b1 = rows[0] // 2, min(disp.shape[1] - 1, rows[1] // 2)
    if b0 > b1:
        return None
    lvl = np.median(disp[:, b0:b1 + 1], axis=1)
    base = max(float(np.median(lvl)), 1e-6)
    first, last = max(0, lo), min(len(lvl) - 1, hi)
    if first > last:
        return None
    k = first + int(np.argmax(lvl[first:last + 1]))
    outside = [float(lvl[j]) for j in range(k - DVD_BAND_REACH, k + DVD_BAND_REACH + 1)
               if abs(j - k) >= DVD_BAND_GAP and 0 <= j < len(lvl)]
    local = float(lvl[k]) / max(max(outside), 1e-6) if outside else 0.0
    return float(lvl[k]), float(lvl[k]) / base, local, k - (lo + hi) // 2


def decode_colour_window(path: str, start: float, duration: float):
    """Frames of a window with their timestamps, chroma at full resolution.

    The DVD is 4:2:0, so its chroma is upsampled back here rather than
    recovered: two lines share every chroma sample and always did."""
    import numpy as np
    cmd = ["ffmpeg", "-nostdin", "-v", "info", "-ss", f"{start:.3f}", "-copyts", "-i", path,
           "-frames:v", str(int(duration * 30) + 2), "-an", "-vf", "showinfo",
           "-pix_fmt", "yuv444p", "-f", "rawvideo", "-"]
    proc = decode(cmd, path)
    w, h = dimensions(path)
    n = len(proc.stdout) // (w * h * 3)
    frames = np.frombuffer(proc.stdout[:n * w * h * 3], dtype=np.uint8).reshape(n, 3, h, w)
    pts = [float(m) for m in __import__("re").findall(r"pts_time:\s*(-?[0-9.]+)",
                                                      proc.stderr.decode("utf-8", "replace"))]
    return frames, pts[:n]


def chroma_anomaly(frame, r0: int, r1: int) -> tuple[float, float, float]:
    """How far rows r0..r1 depart from the frame's own colour, against how
    far the rest of the picture does: (rows, rest, ratio).

    Measured against the frame's own median colour rather than an absolute,
    so a scene that is simply very blue does not read as damage; a band of
    wrong colour departs where the rest of the picture does not."""
    import numpy as np
    u, v = frame[1].astype(np.int16), frame[2].astype(np.int16)
    dev = (np.abs(u - np.median(u)) + np.abs(v - np.median(v))).mean(axis=1)
    band = float(dev[r0:r1 + 1].mean())
    rest = np.concatenate([dev[:r0], dev[r1 + 1:]])
    other = float(rest.mean()) if rest.size else band
    return band, other, band / max(other, 1e-6)


def chroma_verdict(dvd: str, dvd_start: float, dvd_dur: float, dvd_t0: float,
                   d0: float, d1: float, rows: tuple[int, int], search: int) -> tuple[str, str]:
    """(verdict, detail) for a line event the DV's chroma rule found.

    The DV is 4:1:1 and the DVD 4:2:0: on the DV each field carries its own
    chroma, on the DVD the two fields share it. A chroma dropout on one
    field is therefore averaged with its undamaged neighbour by the DVD's
    own encoding, and no measurement of the DVD can recover it. What can
    survive is a disturbance deep enough to move the average -- a band of
    wrong colour -- so that is what is looked for: the rows' departure from
    the frame's own colour, against the rest of the frame.

    Standing out of the frame is not on its own a defect -- it is what a
    coloured object does -- so the rows must also stand out of themselves:
    the same measurement on the frames just outside the event, which a
    dropout is gone by and a red coat crossing the picture is not. This is
    the row band's rule in colour, and for the same reason.

    Finding it says the tape carries the defect. Not finding it says very
    little, and must not be read as the DVD being clean there: the verdict
    is then undecided rather than DV only, which is what a grey measurement
    of a colour defect had been reporting."""
    frames, pts = decode_colour_window(dvd, dvd_start, dvd_dur)
    if len(frames) < 3:
        return "inconclusive", "DVD window could not be read"
    lo, hi = frame_range(pts, dvd_t0, d0, d1, search)
    if lo < 0:
        return "inconclusive", "mapped frames fall outside the DVD window"
    h = frames.shape[2]
    r0, r1 = max(0, rows[0]), min(h - 1, rows[1])
    dev = [chroma_anomaly(frames[f], r0, r1) for f in range(len(frames))]
    cands = []      # (score, level, spatial ratio, local contrast, frame)
    for f in range(max(0, lo), min(len(frames) - 1, hi) + 1):
        level, _, ratio = dev[f]
        outside = [dev[j][0] for j in range(f - DVD_CHROMA_REACH, f + DVD_CHROMA_REACH + 1)
                   if abs(j - f) >= DVD_CHROMA_GAP and 0 <= j < len(dev)]
        local = level / max(max(outside), 1e-6) if outside else 0.0
        cands.append((min(ratio, local), level, ratio, local, f - (lo + hi) // 2))
    if not cands:
        return "inconclusive", "mapped frames fall outside the DVD window"
    passed, (_, level, ratio, local, off) = pick_candidate(
        cands, lambda c: (c[1] >= DVD_CHROMA_FLOOR and c[2] >= DVD_CHROMA_RATIO
                          and c[3] >= DVD_CHROMA_LOCAL))
    detail = (f"DVD chroma rows {rows[0]}-{rows[1]}: colour departs from the frame's by {level:.1f}, "
              f"{ratio:.1f}x the rest of the picture and {local:.1f}x the same rows in the frames just "
              f"outside the event, {off:+d} frame(s) from the mapped time")
    if passed:
        return "on DVD", detail + " -- a band of wrong colour, there and gone, that the tape carries"
    return "inconclusive", (detail + "; the DVD's chroma is shared between the two fields (4:2:0), so a "
                            "one-field colour dropout cannot appear in it -- absence here is not evidence "
                            "the tape is clean")


def line_verdict(dvd: str, dvd_start: float, dvd_dur: float, dvd_t0: float, d0: float, d1: float,
                 rows: tuple[int, int], search: int, a, match_out: dict | None = None) -> tuple[str, str]:
    """(verdict, detail) for a line event: the DV's damaged rows, plus a few
    line pairs either way, are examined on the DVD frames within `search` of
    the mapped time for a line pair whose two fields disagree far more than
    the frame's other lines (spatial) and than that same line does across
    the window (temporal), in luma, against the DVD's own medians and floor.
    Asymmetry against the previous frame is not used here: MPEG-2's B-frames
    already carry part of a defect in the displayed frame before it, which
    damps the change and made the confirmed glitch read 1.6 on the DVD."""
    import numpy as np
    frames, pts = decode_gray_window(dvd, dvd_start, dvd_dur)
    if len(frames) < 3:
        return "inconclusive", "DVD window could not be read"
    lo, hi = frame_range(pts, dvd_t0, d0, d1, search)
    if lo < 0:
        return "inconclusive", "mapped frames fall outside the DVD window"
    h = frames.shape[1] - 8
    x = frames[:, :h].astype(np.int16)
    disp = np.abs(x[:, 0::2] - x[:, 1::2]).mean(axis=2)            # (frames, pairs)
    frame_med = np.median(disp, axis=1)                             # spatial baseline per frame
    line_med = np.median(disp, axis=0)                              # temporal baseline per line
    # A field damaged across most of the frame lifts the whole frame's line
    # median, so no single line stands out of it; the frame stands out of
    # the window instead. Only the mapped frames and their neighbours
    # (MPEG-2 smears a defect into the two B-frames shown before it, and
    # the alignment is good to a frame or so): the DVD's own playback
    # glitches a few frames away are not this event.
    win_med = float(np.median(frame_med))
    centre = (lo + hi) // 2
    whole_lo, whole_hi = max(0, lo, centre - DVD_WHOLE_REACH), min(len(frames) - 1, hi, centre + DVD_WHOLE_REACH)
    for f in (range(whole_lo, whole_hi + 1) if rows[1] - rows[0] + 1 >= DVD_WHOLE_MIN_ROWS else ()):
        fm = float(frame_med[f])
        if fm >= a.dvd_whole_floor and fm >= DVD_WHOLE_JUMP * max(win_med, 1e-6):
            return "on DVD", (f"DVD frame {f - (lo + hi) // 2:+d} from the mapped time: field disparity "
                              f"{fm:.1f} across the frame, {fm / max(win_med, 1e-6):.1f}x the window's {win_med:.1f}")
    r0 = max(0, rows[0] // 2 - a.dvd_line_rows)
    r1 = min(disp.shape[1] - 1, rows[1] // 2 + a.dvd_line_rows)
    cands = []
    for f in range(max(0, lo), min(len(frames) - 1, hi) + 1):
        for k in range(r0, r1 + 1):
            v = float(disp[f, k])
            sp = v / max(float(frame_med[f]), 1e-6)
            tp = v / max(float(line_med[k]), 1e-6)
            cands.append((min(sp, tp), v, sp, tp, 2 * k, f - (lo + hi) // 2))
    passing, (score, v, sp, tp, row, off) = pick_candidate(
        cands, lambda c: c[1] >= a.dvd_line_floor and c[2] >= a.dvd_line_jump and c[3] >= a.dvd_line_jump)
    alone = match_is_unique(cands, (score, v, sp, tp, row, off), 5)
    if passing and match_out is not None:
        match_out.update(offset_frames=off, unique=bool(alone), strength=float(score))
    detail = (f"DVD line: peak disparity {v:.1f} at row {row}, {sp:.1f}x the frame's line median, "
              f"{tp:.1f}x that line's median over the window, {off:+d} frame(s) from the mapped time"
              + ("" if not passing else
                 ", and the only such line in the window" if alone else
                 ", but another line in the window is as strong, so it is not a landmark"))
    if passing:
        return "on DVD", detail
    # A drifting edge lifts the line's median over the window and hides a
    # real match; a compensator's fill is unmistakable whatever the window.
    fill = compensator_fill(frames, lo, hi, rows, DVD_WHOLE_REACH, a) if rows[1] - rows[0] + 1 <= DVD_COPY_MAX_ROWS else None
    if fill:
        r, x0, n, up, be, off = fill
        return "on DVD", (f"DVD line: row {r} is the same field's line above it copied over {n} px from x {x0} "
                          f"(|diff| {up:.1f} against it, {be:.1f} against the lines beside), {off:+d} frame(s) "
                          f"from the mapped time -- a dropout compensator's fill: the tape has the dropout")
    # Between a hairline and a whole damaged field: the rows judged together.
    band = band_lift(disp, lo, hi, rows) if DVD_BAND_MIN_ROWS <= rows[1] - rows[0] + 1 < DVD_WHOLE_MIN_ROWS else None
    if band and band[0] >= DVD_BAND_FLOOR and band[1] >= DVD_BAND_JUMP and band[2] >= DVD_BAND_LOCAL:
        return "on DVD", (f"DVD band rows {rows[0]}-{rows[1]}: disparity {band[0]:.1f} taken together, "
                          f"{band[1]:.1f}x the band's level over the window and {band[2]:.1f}x its level in "
                          f"the frames beside, {band[3]:+d} frame(s) from the mapped time -- damage a band "
                          f"wide, gone by the next frame")
    if band:
        detail += (f"; as a band, rows {rows[0]}-{rows[1]} together read {band[0]:.1f}, {band[1]:.1f}x the "
                   f"window and {band[2]:.1f}x the frames beside")
    if v < a.dvd_line_floor or score < 2.0:
        return "DV only", detail
    return "inconclusive", detail


THUMB = (16, 12)            # the thumbnail that identifies a moment: coarse enough to ignore noise and texture
PLACE_THUMB = (64, 48)      # the thumbnail that tells consecutive frames of a pan apart, for placing a row
PLACE_SAME = 0.98           # a DVD frame this like a DV frame (at PLACE_THUMB) is the same picture
PLACE_SHARP = 0.01          # ...when it beats the DVD frames either side of it by this much


def dv_thumbnails(dv: str, first: int, count: int, size: tuple[int, int] = THUMB, frame_bytes: int | None = None):
    """(count, w*h) float thumbnails of consecutive raw DV frames from
    `first` (fewer at either end of the file: a `first` before frame 0
    shortens the run rather than shifting it, so row i is always frame
    max(first, 0) + i), in one decode. `frame_bytes` is a raw frame's
    size (dv_bytes by default)."""
    import numpy as np
    n = size[0] * size[1]
    if first < 0:
        count += first
        first = 0
    if count <= 0:
        return np.zeros((0, n))
    out = b"".join(dv_frames(dv, first, count, tuple(size), frame_bytes or dv_bytes(dv)))
    a = np.frombuffer(out, dtype=np.uint8)
    return a[:len(a) // n * n].reshape(-1, n).astype(float)


def dvd_thumbnails(dvd: str, start: float, count: int, dvd_start: float, fps: float,
                   size: tuple[int, int] = THUMB):
    """(count, w*h) float thumbnails of consecutive DVD frames from the
    rebased time `start` (located by pts, so the seek's slack does not
    matter), in one decode."""
    import numpy as np
    n = size[0] * size[1]
    out = dvd_select(dvd, f"{start + dvd_start - 0.5 / fps:.4f}", count, tuple(size), fps)
    a = np.frombuffer(out, dtype=np.uint8)
    return a[:len(a) // n * n].reshape(-1, n).astype(float)


def corr_rows(m, v):
    """Correlation of each row of m with v."""
    import numpy as np
    mc = m - m.mean(axis=1, keepdims=True)
    vc = v - v.mean()
    return (mc @ vc) / (np.linalg.norm(mc, axis=1) * np.linalg.norm(vc) + 1e-9)


BREAK_WALK = 150            # frames searched either side of an event for a good picture (5 s)
BREAK_GOOD = 0.9            # a frame is good when it correlates this well with its outward neighbour
BREAK_FLAT = 6.0            # ...and its thumbnail's spread is at least this (a picture spreads 20+;
                            # grey or black stays under 4 even with chroma bleeding into luma)
BREAK_MATCH = 0.9           # a DV anchor is found on the DVD at this correlation or better
BREAK_FROZEN = 0.98         # a DVD frame this close to the DVD's last good picture is a frame hold
BREAK_MIN_FLAT = 3          # flat (grey or black) DV frames that make an event a signal loss or break
BREAK_MIN_DISTURBED = 2     # disturbed DV frames (resembling the picture on neither side of the event)
                            # that make a burst worth comparing with the DVD's own frames across it;
BREAK_SHARED_SHARE = 0.5    # the DVD disturbed over at least this share of them is the tape's damage,
BREAK_CLEAN_SHARE = 0.25    # under this share, with the DVD carrying pictures across, it is the DV's
BREAK_HOLD_MAD = 1.5        # full-resolution mean difference under which a DVD frame repeats the last good one
ANCHOR_SEARCH = 4           # DVD frames either side of the thumbnail's choice compared at full resolution
ANCHOR_RUN = 3              # consecutive frames on the anchor's side of the break compared per candidate
ANCHOR_CLEAR = 0.75         # the best candidate's distance at most this share of the next: a clear match
FULL = (720, 480)
SAME_PICTURE_LEVEL = 40     # a pixel differing by more than this from everything its neighbourhood holds
                            # in the other frame is a difference (see picture_differs)
SAME_PICTURE_DIFFERING = 0.02   # and a frame with more than this fraction of them is not the same picture...
SAME_PICTURE_SLACK = 1.5    # ...unless the good frames beside the event differ by nearly as much themselves
                            # (tape noise, motion, the DVD's frame falling between two DV frames): then up
                            # to this times their fraction passes, never more than SAME_PICTURE_CEILING
SAME_PICTURE_CEILING = 0.06


def disturbance_verdict(dv_disturbed: int, dvd_disturbed: int) -> str | None:
    """Whether a corruption burst is this playback's alone, from how many
    frames of it each transfer's own pictures are disturbed over
    (resembling the good picture on neither side).

    Only the DV-only direction is a verdict. A DVD that carries ordinary
    pictures across frames the DV is disturbed over did not read the
    disturbance off the tape, whatever the frame-difference ratio makes of
    the busy footage around it. The reverse does not follow: a frame
    resembling neither of its neighbours is what a pan past a chain-link
    fence produces as surely as corruption, in both transfers alike, so
    the two being disturbed together says only that the footage is hard --
    not that the tape is damaged. Separating those needs the pictures
    themselves compared, which the same-picture test below does once its
    allowance is not capped under what two transfers of the same frame
    differ by."""
    if dv_disturbed < BREAK_MIN_DISTURBED:
        return None
    if dvd_disturbed <= BREAK_CLEAN_SHARE * dv_disturbed:
        return "DV only"
    return None


def local_range(x):
    """The lowest and the highest value each pixel and its eight neighbours
    take, as two arrays the shape of the picture."""
    import numpy as np
    p = np.pad(x.astype(np.int16), 1, mode="edge")
    h, w = x.shape
    lo = hi = None
    for dy in (0, 1, 2):
        for dx in (0, 1, 2):
            win = p[dy:dy + h, dx:dx + w]
            lo, hi = (win if lo is None else np.minimum(lo, win)), (win if hi is None else np.maximum(hi, win))
    return lo, hi


def outside_range(x, y, level: int) -> float:
    """The fraction of `x` that falls more than `level` outside the range
    `y` takes over the same pixel and its eight neighbours."""
    import numpy as np
    lo, hi = local_range(y)
    xi = x.astype(np.int16)
    return float((np.maximum(lo - xi, xi - hi) > level).mean())


def picture_distance(a, b) -> float:
    """How far apart two frames are, continuously, forgiving the pixel of
    shift between two transfers: the mean amount by which each pixel falls
    outside the range the other frame takes around it, the worse of the two
    directions. Both are first brought to the same mean and spread, so the
    two transfers' levels do not count. picture_differs answers whether two
    frames are the same picture; this ranks near-identical neighbours."""
    import numpy as np

    def level(x):
        x = x.astype(float)
        return (x - x.mean()) / (x.std() + 1e-9) * 40 + 128

    def outside(x, y):
        lo, hi = local_range(y)
        return float(np.maximum(np.maximum(lo - x, x - hi), 0).mean())

    a, b = level(a), level(b)
    return max(outside(a, b), outside(b, a))


def refine_anchor(dv: str, dvd: str, dv_frame: int, side: str, candidates: list[int], w0: float,
                  dvd_t0: float, fps: float) -> tuple[int | None, str]:
    """The DVD frame (an index from w0) that is the DV's anchor frame, chosen
    at full resolution among the thumbnail's near-ties, or None when none
    stands out.

    Thumbnails identify a moment, but at 16x12 neighbouring frames of slow
    footage tie, and at a break the DVD's blank run does not end where the
    DV's does: the DVD recorder resumes on its own terms, and a spliced
    capture joins two recordings. Taking the edge of the tied run as the
    anchor then pairs different pictures -- on a tape blinked at all four
    anchors of a splice and a break, every one was 1-2 frames off. The DV's
    ANCHOR_RUN frames on the anchor's side (ending at the anchor before the
    break, starting there after it) are compared with the DVD's at each
    candidate, and the nearest is taken when it is clearly nearest."""
    import numpy as np
    if len(candidates) < 2:
        return None, "one candidate"
    n = ANCHOR_RUN
    first = dv_frame - (n - 1) if side == "before" else dv_frame
    ours = dv_thumbnails(dv, first, n, size=FULL).reshape(-1, FULL[1], FULL[0])
    lo, hi = min(candidates) - (n - 1), max(candidates) + (n - 1)
    lo = max(lo, 0)
    theirs = dvd_thumbnails(dvd, w0 + lo / fps, hi - lo + 1, dvd_t0, fps, size=FULL).reshape(-1, FULL[1], FULL[0])
    if len(ours) < n:
        return None, "the DV frames could not be read"
    scored = []
    for c in candidates:
        run = range(c - (n - 1), c + 1) if side == "before" else range(c, c + n)
        rows = [j - lo for j in run]
        if min(rows) < 0 or max(rows) >= len(theirs):
            continue
        scored.append((float(np.mean([picture_distance(ours[i], theirs[r]) for i, r in enumerate(rows)])), c))
    if len(scored) < 2:
        return None, "the DVD frames could not be read"
    scored.sort()
    (best, c), (second, _) = scored[0], scored[1]
    if best > ANCHOR_CLEAR * second:
        return None, f"no clear match at full resolution ({best:.2f} against {second:.2f})"
    return c, f"full resolution ({best:.2f} against {second:.2f})"


def picture_differs(a, b, level: int = SAME_PICTURE_LEVEL) -> float:
    """How much of the picture two frames differ over, each judged against
    what the other holds around that pixel, the worse of the two directions.

    Two transfers of the same frame do not line up pixel for pixel: the
    DVD's frame falls between two DV frames and its fields are resampled,
    shifting edges by about a pixel. Compared pixel to pixel that reads as
    a difference over a quarter of a textured picture -- across 57 frame
    pairs the anchored walk had matched, the median was 5.3% of the picture
    and the worst 26%, against the 6% the same-picture test allows at most,
    so the test could only ever fire on dark or flat content. Judged against
    the neighbourhood the same pairs differ over 0.25% at the median and
    0.4% at the ninetieth, while frames a second apart still differ over
    32%: the shift is forgiven and the picture is not.

    The tolerance is the size of the shift, so a defect thinner than a
    pixel or matching its own neighbours goes unseen. That is no loss here,
    where the question is whether a whole frame is the same picture; line
    and field events are judged by their own rules."""
    return max(outside_range(a, b, level), outside_range(b, a, level))


def break_analysis(dv: str, dvd: str, ev: dict, d0: float, d1: float, dv_fps: float,
                   dvd_t0: float) -> tuple[str | None, str, dict | None]:
    """What happened across a whole-frame event, anchored on pictures rather
    than on the drift model: the last good DV frame before the event and the
    first good one after it are found (walking outward past corruption,
    black and grey), each is located on the DVD by picture within the
    mapped window, and the DVD frames between the two matches are sorted
    into picture, disturbed, black, grey and frame-hold.

    A recording break on the tape shows on both transfers, but the DVD
    recorder mutes and resumes on its own terms, so the gap differs in
    length and the alignment offset differs on the two sides of it; the
    drift model, interpolating across the break, compares the DV's loss
    with DVD frames still showing the picture before it and reads DV only.

    Returns (verdict or None when the anchors were not found, detail,
    anchors); the anchors dict feeds the break still."""
    import numpy as np
    f0, f1 = int(ev["start_frame"]), int(ev["start_frame"]) + int(ev.get("frame_count") or 1) - 1
    # DV anchors: walk outward from the event to a frame that is not flat
    # and matches the next frame further out (a picture that continues).
    before = dv_thumbnails(dv, f0 - BREAK_WALK, BREAK_WALK)          # frames max(0, f0-WALK) .. f0-1
    after = dv_thumbnails(dv, f1 + 1, BREAK_WALK)                    # frames f1+1 ..
    def good(a, b):
        return a.std() >= BREAK_FLAT and b.std() >= BREAK_FLAT and correlation(list(a), list(b)) >= BREAK_GOOD
    last_good = next((f0 - 1 - k for k in range(len(before) - 1) if good(before[-1 - k], before[-2 - k])), None)
    first_good = next((f1 + 1 + k for k in range(len(after) - 1) if good(after[k], after[k + 1])), None)
    if last_good is None or first_good is None:
        side = ("the DV ends at the event" if first_good is None and len(after) < 2
                else "no steady picture within 5 s " + ("before" if last_good is None else "after") + " the event")
        return None, f"break: {side}", None
    tl, tf = last_good / dv_fps, first_good / dv_fps
    # DVD search: the mapped window widened by the DV gap either side.
    gap = tf - tl
    w0 = max(0.0, d0 - gap - 3.0)
    n = int((d1 - d0 + 3 * gap + 6.0) * dv_fps) + 2
    thumbs = dvd_thumbnails(dvd, w0, n, dvd_t0, dv_fps)
    if len(thumbs) < 3:
        return None, "break: DVD window could not be read", None
    a = dv_thumbnails(dv, last_good, 1)[0]
    b = dv_thumbnails(dv, first_good, 1)[0]
    ca, cb = corr_rows(thumbs, a), corr_rows(thumbs, b)
    if ca.max() < BREAK_MATCH or cb.max() < BREAK_MATCH:
        side = "last good frame before" if ca.max() < BREAK_MATCH else "first good frame after"
        return None, (f"break: DV {hms(tl)} (f{last_good}) is the last good frame before and {hms(tf)} "
                      f"(f{first_good}) the first after; the {side} the event is not on the DVD within "
                      f"{hms(w0)}-{hms(w0 + n / dv_fps)} (best match {min(ca.max(), cb.max()):.2f})"), None
    # Several DVD frames can match equally (a static scene, slow motion):
    # of those within a hair of the best, the one nearest the moment the
    # drift model expects.
    def nearest(cr, expect):
        ok = [i for i in range(len(cr)) if cr[i] >= max(BREAK_MATCH, cr.max() - 0.005)]
        return min(ok, key=lambda i: abs(i - expect))
    ia = nearest(ca, (d0 + (last_good - f0) / dv_fps - w0) * dv_fps)
    ib = nearest(cb, (d0 + (first_good - f0) / dv_fps - w0) * dv_fps)
    if ib <= ia:
        return None, (f"break: DV {hms(tl)} (f{last_good}) and {hms(tf)} (f{first_good}) match the DVD "
                      f"in the wrong order ({hms(w0 + ia / dv_fps)}, {hms(w0 + ib / dv_fps)})"), None
    # Where the DVD mutes, the break's edge is exact even in a static scene:
    # the run of frames matching the last good picture ends at the first
    # non-picture frame, and the run matching the first good picture starts
    # after the last one. Only a run that ends in ordinary pictures (slow
    # motion, the DVD carrying on) leaves the anchor at the model's best
    # guess and ambiguous.
    def non_picture(t, ref):        # mute, disturbance or a cut: no longer the picture beside it
        return t.mean() < 20 or t.std() < BREAK_FLAT or correlation(list(ref), list(t)) < BREAK_MATCH
    j = ia
    while j + 1 < len(thumbs) and ca[j + 1] >= max(BREAK_MATCH, ca.max() - 0.005):
        j += 1
    edge_a = j + 1 < len(thumbs) and non_picture(thumbs[j + 1], thumbs[j])
    if edge_a:
        ia = j
    j = ib
    while j - 1 > ia and cb[j - 1] >= max(BREAK_MATCH, cb.max() - 0.005):
        j -= 1
    edge_b = j - 1 > ia and non_picture(thumbs[j - 1], thumbs[j])
    if edge_b:
        ib = j
    def unique(cr, i):
        return sum(1 for k in range(len(cr)) if cr[k] >= cr[i] - 0.005 and abs(k - i) > 2) == 0
    unambiguous = [bool(edge_a or unique(ca, ia)), bool(edge_b or unique(cb, ib))]
    # The thumbnail's choice, edge or not, is refined at full resolution
    # among the frames around it that still show a picture.
    how = ["edge" if edge_a else "thumbnail", "edge" if edge_b else "thumbnail"]
    for k, (side, cr, pick, dv_frame) in enumerate((("before", ca, ia, last_good), ("after", cb, ib, first_good))):
        near = [j for j in range(pick - ANCHOR_SEARCH, pick + ANCHOR_SEARCH + 1)
                if 0 <= j < len(thumbs) and cr[j] >= BREAK_MATCH
                and (j < ib if side == "before" else j > ia)]
        chosen, why = refine_anchor(dv, dvd, dv_frame, side, near, w0, dvd_t0, dv_fps)
        if chosen is not None:
            if side == "before":
                ia = chosen
            else:
                ib = chosen
            unambiguous[k] = True
            how[k] = why
        else:
            how[k] += f"; {why}"
    if ib <= ia:
        return None, (f"break: at full resolution DV {hms(tl)} (f{last_good}) and {hms(tf)} (f{first_good}) "
                      f"match the DVD in the wrong order ({hms(w0 + ia / dv_fps)}, {hms(w0 + ib / dv_fps)})"), None
    unambiguous = tuple(unambiguous)
    dvd_last, dvd_first = w0 + ia / dv_fps, w0 + ib / dv_fps
    between = thumbs[ia + 1:ib]
    kinds = {"black": 0, "grey": 0, "frame hold": 0, "disturbed": 0, "picture": 0}
    ref = thumbs[ia]
    held = []
    dvd_map = []                 # one letter per frame between: k black, g grey, h held, X disturbed, a/b picture
    for j, t in enumerate(between):
        ca_, cb_ = correlation(list(ref), list(t)), correlation(list(thumbs[ib]), list(t))
        if t.mean() < 20:
            kinds["black"] += 1
            dvd_map.append("k")
        elif t.std() < BREAK_FLAT:
            kinds["grey"] += 1
            dvd_map.append("g")
        elif ca_ >= BREAK_FROZEN:
            held.append(j)
            dvd_map.append("h")
        elif ca_ < 0.5 and cb_ < 0.5:
            kinds["disturbed"] += 1
            dvd_map.append("X")
        else:
            kinds["picture"] += 1
            dvd_map.append("a" if ca_ >= cb_ else "b")
    if held:
        # A held frame repeats the last good picture exactly; a static
        # scene only looks the same at thumbnail scale and keeps the
        # tape's noise from frame to frame. Judged at full resolution on a
        # sample against the DVD's last good frame.
        full, fpts = decode_gray_window(dvd, dvd_last, (ib - ia + 1) / dv_fps + 0.1)
        ref_full = full[0].astype(np.int16) if len(full) else None
        sample = sorted({held[round(i * (len(held) - 1) / 4)] for i in range(5)})
        repeats = 0
        for j in sample:
            k = j + 1
            if ref_full is not None and k < len(full) and \
                    float(np.abs(full[k].astype(np.int16) - ref_full).mean()) < BREAK_HOLD_MAD:
                repeats += 1
        if repeats * 2 > len(sample):
            kinds["frame hold"] += len(held)
        else:
            kinds["picture"] += len(held)
            for j in held:               # the map says what the count says
                dvd_map[j] = "a"
    dv_gap, dvd_gap = first_good - last_good - 1, ib - ia - 1
    summary = ", ".join(f"{v} {k}" for k, v in kinds.items() if v)
    off_before, off_after = dvd_last - tl, dvd_first - tf
    dv_between = dv_thumbnails(dv, last_good + 1, dv_gap) if dv_gap > 0 else []
    dv_flat = sum(1 for t in dv_between if t.std() < BREAK_FLAT)
    # The same map for the DV's frames between its anchors: side by side
    # the two maps show whether the two transfers break the same way, which
    # five sampled tiles cannot when good and bad frames alternate.
    dv_map = []
    for t in dv_between:
        ca_, cb_ = correlation(list(a), list(t)), correlation(list(b), list(t))
        dv_map.append("k" if t.mean() < 20 else "g" if t.std() < BREAK_FLAT
                      else "X" if ca_ < 0.5 and cb_ < 0.5 else "a" if ca_ >= cb_ else "b")
    detail = (f"break: DV last good {hms(tl)} (f{last_good}), first good {hms(tf)} (f{first_good}), "
              f"{dv_gap} frames between ({dv_flat} flat); DVD last good {hms(dvd_last)}, first good "
              f"{hms(dvd_first)}, {dvd_gap} frames between ({summary or 'none'}); offset DVD-DV "
              f"{off_before:+.3f} s before, {off_after:+.3f} s after; matched by {how[0]} before, "
              f"{how[1]} after")
    anchors = {"dv_last_good": last_good, "dv_first_good": first_good, "dvd_last_good": dvd_last,
               "dvd_first_good": dvd_first, "dv_between_flat": dv_flat, "dvd_between": kinds,
               "dv_map": "".join(dv_map), "dvd_map": "".join(dvd_map),
               "offset_before": off_before, "offset_after": off_after,
               "matched_by": {"before": how[0], "after": how[1]},
               "unambiguous_before": unambiguous[0], "unambiguous_after": unambiguous[1]}
    if dv_flat >= BREAK_MIN_FLAT:
        # A signal loss or recording break on the DV (flat grey or black
        # frames). The DVD shows it too (black, grey, a held frame,
        # disturbance) or omits it (the recorder stopped, so the two good
        # pictures adjoin): either way the tape has the break. Only a DVD
        # carrying ordinary pictures across the DV's gap makes the loss
        # this playback's alone.
        if dvd_gap - kinds["picture"] >= max(1, dvd_gap // 2) or dvd_gap <= 2:
            return "on DVD", detail, anchors
        return "DV only", detail, anchors
    # No flat frames, but the DV's own pictures disturbed across the event:
    # a corruption burst rather than a signal loss, and the same question a
    # break asks -- does the DVD carry ordinary pictures across it? Both
    # maps are built the same way, each transfer's thumbnails against its
    # own anchors, so the two counts are comparable. This is what the
    # frame-difference rule cannot answer in busy footage, where motion
    # alone lifts the DVD's difference to twice its median.
    # Only for the kinds the frame-difference rule judges by corruption: a
    # blank whose frames are dark rather than flat also reads as disturbed,
    # and it is better served by the same-picture test below.
    dv_disturbed, dvd_disturbed = dv_map.count("X"), dvd_map.count("X")
    if ev.get("type") in ("corrupt", "spike") and dv_disturbed:
        shared = (f"; the DV's pictures are disturbed over {dv_disturbed} frame(s) of the event and the "
                  f"DVD's over {dvd_disturbed}")
        if disturbance_verdict(dv_disturbed, dvd_disturbed) == "DV only":
            return "DV only", detail + shared + " -- the DVD carries pictures across it", anchors
        detail += shared
    # No flat frames: a corruption burst, or footage the detector misread
    # (a dark scene, a pan). If the DV's own frames through the event are
    # each on the DVD, the two transfers carry the same pictures and there
    # is no loss to judge; a burst of corruption is left to the
    # frame-difference rule, which measures it.
    # Each sampled DV frame must be on the DVD twice over: the thumbnail
    # finds the DVD frame (scene similarity), and at full resolution the
    # two must differ (picture_differs) over less than
    # SAME_PICTURE_DIFFERING of the picture, which a localised glitch -- a
    # block of garbage the thumbnail cannot see -- fails. The good frames
    # either side, matched already, say how much these two transfers differ
    # when they carry the same picture, and the event's frames are allowed
    # that much and half again: an anchor the walk placed wrongly then
    # makes the test permissive rather than impossible, which is what
    # SAME_PICTURE_CEILING is for.
    def differing(f_dv, t_dvd):
        g_dv = gray_frame(dv, True, f_dv, 0.0, 0.0, dv_fps)
        g_dvd = gray_frame(dvd, False, 0, t_dvd, dvd_t0, dv_fps)
        if g_dv is None or g_dvd is None:
            return None
        return picture_differs(g_dv, g_dvd)
    beside = [x for x in (differing(last_good, dvd_last), differing(first_good, dvd_first)) if x is not None]
    allowed = min(SAME_PICTURE_CEILING, max(SAME_PICTURE_DIFFERING, SAME_PICTURE_SLACK * max(beside, default=0.0)))
    # A sampled frame can fail to be compared at all -- it is flat, no DVD
    # frame of the window resembles it, a decode failed -- and that is not
    # a measurement of how much the pictures differ. Reporting `worst`
    # regardless said "0.0% differs" for a frame nothing was measured on,
    # which reads as agreement and is the opposite of what happened, so
    # what stopped the comparison is carried out instead.
    sample = sorted({f0 + round(i * (f1 - f0) / 4) for i in range(5)})
    matched = 0
    worst = 0.0
    stopped = None
    for f in sample:
        t = dv_thumbnails(dv, f, 1)
        if not len(t):
            stopped = f"DV frame {f} could not be read"
            break
        if t[0].std() < BREAK_FLAT:
            stopped = f"DV frame {f} is flat, so it is on no picture"
            break
        cr = corr_rows(thumbs, t[0])
        j = int(np.argmax(cr))
        if cr[j] < BREAK_MATCH:
            stopped = (f"DV frame {f} matches no DVD frame of the window "
                       f"(best correlation {cr[j]:.2f}, {BREAK_MATCH:g} needed)")
            break
        d = differing(f, w0 + j / dv_fps)
        if d is None:
            stopped = f"the DVD frame for DV frame {f} could not be read"
            break
        worst = max(worst, d)
        if d > allowed:
            break                      # measured: the fraction speaks for itself
        matched += 1
    beside_note = (f"; the good frames beside it differ by {100 * max(beside):.1f}%, so up to "
                   f"{100 * allowed:.1f}% passes") if beside else ""
    if matched == len(sample):
        return ("same picture", detail + f"; the DV's frames through the event are all on the DVD "
                f"(at most {100 * worst:.1f}% of a frame differs{beside_note})", anchors)
    why = stopped or f"{100 * worst:.1f}% of a frame differs"
    return None, detail + f"; not the same pictures ({why}{beside_note})", anchors


def whole_frame_verdict(kind: str, yavg: list[float], ydif: list[float],
                        lo: int, hi: int, a) -> tuple[str, str]:
    """(verdict, detail) for a blank/flash/corrupt event on the DVD frames
    [lo, hi] of a window, judged against the window's median."""
    if not yavg:
        return "inconclusive", "DVD window could not be read"
    lo = max(0, lo)
    hi = min(len(yavg) - 1, hi)
    if hi < lo:
        return "inconclusive", "mapped frames fall outside the DVD window"
    base_y = median(yavg)
    seg_y = yavg[lo:hi + 1]
    if kind in ("blank", "flash+blank"):
        dip = base_y - min(seg_y)
        rise = max(seg_y) - base_y
        detail = f"DVD luma median {base_y:.1f}, dip {dip:.1f}, rise {rise:.1f}"
        if kind == "blank":
            if dip >= a.dvd_luma_dip:
                return "on DVD", detail
            if dip < a.dvd_luma_dip / 3:
                return "DV only", detail
            return "inconclusive", detail
        # The DVD recorder clips the FM-overload flash that precedes a
        # signal loss and mutes to grey, so the dip is the shared signature
        # and the rise is only reported.
        if dip >= a.dvd_luma_dip:
            return "on DVD", detail
        if dip < a.dvd_luma_dip / 3 and rise < a.dvd_flash / 3:
            return "DV only", detail
        return "inconclusive", detail
    base_d = max(median(ydif), 1e-6)
    peak = max(ydif[lo:hi + 1])
    detail = f"DVD YDIF median {base_d:.1f}, peak {peak:.1f} ({peak / base_d:.1f}x)"
    if peak >= a.dvd_ydif_floor and peak >= a.dvd_ydif_jump * base_d:
        return "on DVD", detail
    # No DVD frame reaches the level a corruption registers at, or none
    # stands out of the window's own activity (sparkling water, a pan).
    if peak < a.dvd_ydif_floor or peak < 1.5 * base_d:
        return "DV only", detail
    return "inconclusive", detail


def band_verdict(bands: list[list[float]], hot: int, lo: int, hi: int,
                 centre: int = -1, match_out: dict | None = None) -> tuple[str, str]:
    """(verdict, detail) for a row-band event: the DV's band and one either
    side, over the DVD frames [lo, hi], judged by the three tests the
    detector applied on the DV -- the band's frame-to-frame difference
    standing out from the frame's other bands, rising above its own recent
    level, and falling back afterwards.

    The last test is what separates a defect from motion: a pan lifts a band
    for as long as it lasts, a dropout is over and the band is quiet again.
    The whole-frame rule cannot stand in for any of this, because a band a
    tenth of the picture high barely moves the frame's mean."""
    n_bands = len(bands)
    if not n_bands or not bands[0]:
        return "inconclusive", "DVD window could not be read"
    n = len(bands[0])
    lo, hi = max(0, lo), min(n - 1, hi)
    if hi < lo:
        return "inconclusive", "mapped frames fall outside the DVD window"
    cands = []      # (score, level, spatial, temporal, return fraction, band, frame)
    for b in range(max(0, hot - 1), min(n_bands, hot + 2)):
        for f in range(lo, hi + 1):
            level = bands[b][f]
            others = [bands[k][f] for k in range(n_bands) if k != b]
            spatial = level / max(median(others), 1e-6)
            before = bands[b][max(0, f - DVD_ROW_WIN):f]
            temporal = level / max(median(before) if before else 1e-6, 1e-6)
            after = bands[b][f + 1:f + 1 + DVD_ROW_WIN]
            returns = (median(after) if after else 0.0) / max(level, 1e-6)
            cands.append((min(spatial, temporal), level, spatial, temporal, returns, b, f))
    _, (score, level, spatial, temporal, returns, b, f) = pick_candidate(
        cands, lambda c: (c[1] >= DVD_ROW_FLOOR and c[2] >= DVD_ROW_RATIO
                          and c[3] >= DVD_ROW_JUMP and c[4] <= DVD_ROW_RETURN))
    where = f"{f - centre:+d} frame(s) from the mapped time" if centre >= 0 else f"index {f}"
    detail = (f"DVD band {b + 1}/{n_bands}: frame difference {level:.1f}, {spatial:.1f}x the frame's "
              f"other bands, {temporal:.1f}x its own level before, falling back to {returns:.2f} of it "
              f"after, {where}")
    # Nothing the DVD shows here reaches the level a band defect registers at,
    # or the weaker of its two ratios is too small to be a defect at all --
    # the line rule's form, this being the other rule that judges part of the
    # picture rather than the whole of it.
    if level < DVD_ROW_FLOOR or score < 2.0:
        return "DV only", detail
    # A band lifted on the DVD as well is NOT the tape's damage confirmed.
    # This measures the same quantity on the same footage twice, so a band
    # high in both is as consistent with the picture moving as with the tape
    # being damaged -- a pan, or a hand crossing the lens, disturbs both
    # transfers exactly as a dropout would. Fourteen band events measured
    # this way all read as damage and all were motion. The return test was
    # meant to separate them and does not: a brief pan falls back to
    # baseline as surely as a dropout does. Telling the two apart needs the
    # pictures compared, not this quantity recomputed, so the measurement is
    # reported and the event goes to a reviewer.
    return "inconclusive", detail


def field_verdict(bands: dict, band: int, lo: int, hi: int, a,
                  centre: int = -1, match_out: dict | None = None) -> tuple[str, str]:
    """(verdict, detail) for a field event: search bands band±1 and frames
    [lo, hi] of the DVD window for the detector's single-field signature.
    `centre` is the index of the mapped frame, for the report."""
    intra = bands.get("intra") or []
    if not intra:
        return "inconclusive", "DVD window could not be read"
    n_bands = len(intra)
    n = len(intra[0])
    lo = max(1, lo)
    hi = min(n - 1, hi)
    if hi < lo:
        return "inconclusive", "mapped frames fall outside the DVD window"
    cands = []      # (value, jump, asym, band, frame)
    for b in range(max(0, band - 1), min(n_bands, band + 2)):
        base = max(median(intra[b]), 1e-6)
        for f in range(lo, hi + 1):
            v = intra[b][f]
            de, do = bands["even"][b][f], bands["odd"][b][f]
            cands.append((v, v / base, max(de, do) / max(min(de, do), 1e-6), b, f))
    passing, (v, jump, asym, b, f) = pick_candidate(
        cands, lambda c: c[0] >= a.dvd_field_floor and c[1] >= a.dvd_jump and c[2] >= a.dvd_asym)
    alone = match_is_unique(cands, (v, jump, asym, b, f), 4)
    if passing and match_out is not None and centre >= 0:
        match_out.update(offset_frames=f - centre, unique=bool(alone), strength=float(v))
    where = f"{f - centre:+d} frame(s) from the mapped time" if centre >= 0 else f"index {f}"
    detail = (f"DVD band {b + 1}: peak disparity {v:.1f} = {jump:.1f}x its median, "
              f"asymmetry {asym:.1f}, {where}"
              + ("" if not passing else
                 ", and the only such band in the window" if alone else
                 ", but another moment in the window is as strong, so it is not a landmark"))
    if passing:
        return "on DVD", detail
    if v < a.dvd_field_floor and jump < 1.5:
        return "DV only", detail
    return "inconclusive", detail


NOT_COMPARED = "not compared"


SCENE_EDGE = 1.25          # a flagged line on an edge this many times its disparity, in the frames either side...
SCENE_PERSIST = 0.4        # ...or whose disparity stays at this fraction in them...
SCENE_FOUND = 0.5          # ...and whose own pixels are in one of them to within this fraction of it, is the picture's
SCENE_HOT = 20             # the field disparity that marks a column of the flagged line


def scene_detail(frames: dict, rows: tuple[int, int]) -> tuple[bool, str, bool]:
    """Whether a line event is the picture's own horizontal detail -- a
    grille, a fence rail, a window frame -- rather than a dropout: the
    field disparity the detector flags is also what a sharp horizontal edge
    makes when it moves between the two fields. `frames` holds the DV's
    luma at the event frame (0) and the frames either side (-1, 1).

    On each line of the flagged rows with disparity to speak of, at the
    columns where it is flagged, a dropout lands wherever it lands, flat
    picture included, and is gone by the next frame. The picture's edge
    is there in the frames either side too: a strong vertical gradient
    within a field crossing the flagged line or the line either side of
    it (SCENE_EDGE times the disparity, in both), or the disparity itself
    staying (SCENE_PERSIST of it, in both). And the flagged line's own
    pixels are in one of those frames, on the same line or the one either
    side a few pixels along (to within SCENE_FOUND of the disparity),
    where a dropout's streak is not -- so an edge beside a dropout, still
    there when the dropout has gone, cannot stand for it. Nothing further
    than a line away is looked at: an edge moves a line between the
    fields. The line with the strongest disparity decides, unless another
    looks like a dropout -- gone from the frames either side, its pixels
    not in them (more than SCENE_FOUND away) -- which keeps the event: a
    span can join a dropout to the rail beside it.
    Calibrated on the 415 repairs of 2026-09-29 by eye: every one
    these tests catch was a horizontal edge looking the same in all three
    frames, and none of the real dropouts, combing or noise bursts looked
    at passed them. (is the scene's, the deciding line's measurements,
    whether a dropout-like line kept an event its strongest line called the
    scene's)."""
    verdicts = []
    for r, level, edge, persist, found in line_measures(frames, rows):
        scene = (edge >= SCENE_EDGE or persist >= SCENE_PERSIST) and found <= SCENE_FOUND
        dropout = persist < SCENE_PERSIST and found > SCENE_FOUND
        verdicts.append((scene, dropout, level, f"row {r}: disparity {level:.0f} on an edge {edge:.2f}x as strong "
                                                f"in the frames either side, {persist:.2f} of it staying there, the "
                                                f"line itself found there to {found:.2f}"))
    if not verdicts:
        return False, "", False
    # A row of the span that looks like a dropout -- gone from the frames
    # either side, its pixels nowhere near in them -- keeps the event, and
    # is the one named: a span can join a dropout to the rail beside it.
    # Otherwise the strongest row decides.
    dropouts = [v for v in verdicts if v[1]]
    strongest = max(verdicts, key=lambda v: v[2])
    if dropouts:
        return False, max(dropouts, key=lambda v: v[2])[3], strongest[0]
    return strongest[0], strongest[3], False


def line_measures(frames: dict, rows: tuple[int, int]) -> list[tuple[int, float, float, float, float]]:
    """(row, disparity, edge, persistence, found) for each line of `rows`
    with disparity to speak of in the event frame, at the columns where it
    is flagged -- the measures scene_detail judges by: the vertical
    gradient within a field crossing that line or the one either side of it
    in the frames either side (the smaller of the two), the share of the
    disparity staying in them, and how far the line's own pixels are from
    the nearest match in them, a line up or down and a few pixels along,
    each against the disparity."""
    import numpy as np
    g, prev, nxt = (frames[k].astype(np.int16) for k in (0, -1, 1))

    def disparity(x):
        d = np.zeros_like(x)
        d[1:-1] = np.abs(x[1:-1] - (x[:-2] + x[2:]) // 2)
        return d
    d0, dp, dn = disparity(g), disparity(prev), disparity(nxt)
    out = []
    for r in range(max(3, rows[0]), min(g.shape[0] - 5, rows[1]) + 1):
        line = d0[r, 8:-8]
        hot = line >= max(SCENE_HOT, float(np.percentile(line, 75)))
        if hot.sum() < 8:
            continue
        cols = np.flatnonzero(hot) + 8
        level = float(line[hot].mean())
        # Within a field (rows two apart), edges crossing lines r-1, r and r+1.
        edge = [np.abs(n[r - 2:r + 1, cols] - n[r:r + 3, cols]).max(axis=0) for n in (prev, nxt)]
        edge = float(np.median(np.minimum(*edge))) / max(level, 1.0)
        persist = float(np.median(np.minimum(dp[r, cols], dn[r, cols]) / np.maximum(d0[r, cols], 1)))
        here = g[r, cols]
        found = min(float(np.median(np.abs(here - n[r + dy, np.clip(cols + dx, 0, g.shape[1] - 1)])))
                    for n in (prev, nxt) for dy in (-1, 0, 1) for dx in range(-3, 4)) / max(level, 1.0)
        out.append((r, level, edge, persist, found))
    return out


def dv_scene_test(dv: str):
    """scene_detail for events of `dv`, reading the frames it needs; the
    events of a dense cluster share frames, which are read once. The
    detector merges consecutive flagged frames into one event with their
    rows combined, so each of its frames is tested: the event is the
    scene's only when every one is. (is the scene's, measurements, frame):
    for an event kept against the scene's evidence -- an earlier frame of
    it the scene's, or a dropout-like line outvoting its strongest -- the
    frame that kept it and that line's measurements, which the log and the
    stills show; for any other event kept, no frame and no measurements."""
    @functools.lru_cache(maxsize=64)
    def frame(f: int):
        return gray_frame(dv, True, f, 0.0, 0.0, 0.0)

    def test(ev: dict) -> tuple[bool, str, int | None]:
        if ev.get("type") != "line" or not ev.get("rows"):
            return False, "", None
        first = int(ev.get("start_frame") or 0)
        rows = (int(ev["rows"][0]), int(ev["rows"][1]))
        details = []
        for f in range(first, first + max(1, int(ev.get("frame_count") or 1))):
            frames = {k: frame(f + k) for k in (-1, 0, 1)} if f > 0 else {}
            if len(frames) < 3 or any(v is None for v in frames.values()):
                return False, "", None
            is_scene, detail, against = scene_detail(frames, rows)
            if not is_scene:
                if details or against:
                    return False, f"frame {f}, {detail}", f
                return False, "", None
            details.append(f"frame {f}, {detail}")
        return True, "; ".join(details), None
    return test


def scene_kept_line(r: dict) -> list[str]:
    """The heading line of a still for an event kept against the scene's
    evidence: which frame and line kept it, the one to look at."""
    kept = r.get("scene_kept")
    if not kept:
        return []
    return [f"Kept as a possible dropout, not the picture's own detail, by {kept['detail']} -- "
            f"the large pair shows that frame"]


def in_overscan(ev: dict) -> bool:
    """Whether an event lies on the first lines of the picture, in the
    overscan a television does not show (TOP_LINE_ROWS)."""
    rows = ev.get("rows")
    return bool(rows) and int(rows[0]) <= 1 and int(rows[1]) - int(rows[0]) + 1 <= TOP_LINE_ROWS


def is_marked(ev: dict) -> bool:
    """Whether an event is on a moment marked by hand: one of its sources
    is a glitches.tsv mark (build_dropout_findings names them so)."""
    return any(src.startswith("glitches.tsv") for src in (ev.get("source") or "").split("; "))


DECIDED_REACH = 2   # frames either side within which a decision's event is the scan's event of that kind
ACTING_MARKS = ("splice", "recapture", "repair")


def decided_test(decided: list[dict]):
    """A test of a scan event against the review's decisions (`decided`:
    [{"frame", "frames", "type", "marks"}], one per decision the ledger
    holds for the tape): (whether a decision is about it, whether that
    decision acts on it -- splice, recapture or repair)."""
    def test(ev):
        first = int(ev.get("start_frame") or 0)
        last = first + int(ev.get("frame_count") or 1) - 1
        hit = [d for d in decided if d["type"] == ev.get("type")
               and d["frame"] <= last + DECIDED_REACH and first <= d["frame"] + d["frames"] - 1 + DECIDED_REACH]
        return bool(hit), any(m in ACTING_MARKS for d in hit for m in d["marks"].split(","))
    return test


def representatives(record: dict, all_events: bool, scene=None, decided=()) -> list[dict]:
    """The events to judge: one representative per line cluster -- the
    strongest event in the visible picture -- unless `all_events`: a dense
    stretch of hairline dropouts is one finding, and its strongest event is
    the one worth a still. A dropout on the first lines measures strongest
    of all, having nothing above it to be filled from, yet lies in the
    overscan; so an overscan event represents its cluster only when the
    whole cluster is in the overscan. With every event, each is judged and
    (with a DVD) each stretch gets a verdict of its own from the balance.

    `scene`, a test of an event (dv_scene_test), sets aside events that are
    the picture's own detail: a cluster is represented by its strongest
    event that is not, whichever it is, and set aside whole only when every
    event in it is. An event kept against the scene's evidence carries the
    frame that kept it (`scene_kept`: frame, measurements), which the log
    lists and the stills show.

    An event on a moment marked by hand (is_marked) is judged on its own as
    well as any representative, unless the scene sets it aside; so is one
    the review has decided (`decided`, decided_test) -- a decision is about
    that event, and must find it listed. A cluster whose decided event was
    acted on -- spliced, recaptured or repaired -- has every event judged on
    its own: the review saw only its strongest, and the others, never shown,
    are dropouts as often as not where it is one."""
    events = record.get("events") or []
    clusters = record.get("clusters") or []
    set_aside, kept_against = [], {}
    about = decided_test(list(decided))
    opened, own = [], 0

    def kept_by(ev):
        if scene is None:
            return True
        is_scene, detail, *frame = scene(ev)
        if is_scene:
            set_aside.append((ev, detail))
        elif frame and frame[0] is not None:
            kept_against[id(ev)] = {"frame": int(frame[0]), "detail": detail}
        return not is_scene

    def copy(ev):
        out = dict(ev)
        if id(ev) in kept_against:
            out["scene_kept"] = kept_against[id(ev)]
        return out
    if not clusters or all_events:
        kept = [copy(ev) for ev in events if kept_by(ev)]
    else:
        members: dict[int, list[dict]] = {}
        kept = []
        for ev in events:
            ci = ev.get("cluster")
            if ci is None:
                if kept_by(ev):
                    kept.append(copy(ev))
                continue
            members.setdefault(ci, []).append(ev)
        for ci, evs in members.items():
            evs.sort(key=lambda e: (not in_overscan(e), float(e.get("peak_value") or 0)), reverse=True)
            if any(about(e)[1] for e in evs):
                whole = [copy(e) for e in evs if kept_by(e)]
                opened.append((ci, len(evs), len(whole)))
                kept += whole
                continue
            ev = next((e for e in evs if kept_by(e)), None)
            # An event on a moment marked by hand is judged as a finding of
            # its own, whatever its cluster's strongest event: the mark says
            # that moment matters, and as one of a cluster it would not be
            # shown. The members before the representative have been tested
            # against the scene already, and failed; the rest are tested now.
            tested = len(evs) if ev is None else evs.index(ev) + 1
            alone = [copy(e) for e in evs[tested:] if (is_marked(e) or about(e)[0]) and kept_by(e)]
            own += sum(1 for e in alone if not is_marked(e))
            kept += alone
            if ev is None:
                continue
            c = clusters[ci]
            ev = copy(ev)
            ev["cluster_count"] = c["count"]
            ev["cluster_start_secs"], ev["cluster_end_secs"] = c["start_secs"], c["end_secs"]
            kept.append(ev)
        kept.sort(key=lambda e: e["start_secs"])
        print(f"Clusters:  {len(events)} events reduced to {len(kept)} "
              f"({sum(1 for c in clusters if c['count'] >= 3)} dense stretches represented by their strongest event)")
        if opened:
            print(f"Decided:   {len(opened)} cluster(s) whose decided event was acted on judged whole, "
                  f"{sum(n for _, _, n in opened)} event(s) shown each on its own: "
                  + ", ".join(f"{hms(float(clusters[ci]['start_secs']))} ({n} of {count})" for ci, count, n in opened))
        if own:
            print(f"Decided:   {own} decided event(s) inside a cluster judged on their own")
    if set_aside:
        print(f"Scene:     {len(set_aside)} line event(s) set aside as the picture's own detail -- a horizontal "
              f"edge moving between the fields, the same in the frames either side, not a dropout:")
        for ev, detail in set_aside:
            print(f"             {hms(float(ev['start_secs']))} (frame {ev.get('start_frame')}): {detail}")
    against = [ev for ev in kept if ev.get("scene_kept")]
    if against:
        print(f"Kept:      {len(against)} line event(s) kept against the scene's evidence, each by a frame and "
              f"line that look like a dropout (the stills show that frame):")
        for ev in against:
            print(f"             {hms(float(ev['start_secs']))} (frame {ev.get('start_frame')}): "
                  f"{ev['scene_kept']['detail']}")
    return kept


def judge_without_dvd(args, record: dict, events: list[dict], dv: str) -> int:
    """The findings of a capture with no other transfer to compare against:
    every event is listed, most severe first, with the DV's own stills and
    the verdict "not compared". Whether the tape carries a defect or that
    playback made it cannot be told from one capture, so a recapture is
    offered with its outcome unknown in advance, and the in-place repair
    named for when it does not help. Only an event on the top line, in the
    overscan, is set aside as minor, as with a DVD."""
    dv_fps = float(record.get("fps") or dd.probe_fps(dv))
    _, dv_h = dimensions(dv)
    crop_bottom = record.get("row_crop_bottom")
    crop_bottom = dd.ROW_CROP_BOTTOM_DEFAULT if crop_bottom is None else max(0, int(crop_bottom))
    band_rows = (dv_h - crop_bottom) // args.bands
    repo = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
    print(f"DV:        {dv}")
    print(f"Events:    {len(events)}  from {args.events}")
    print("Verdicts:  not compared -- no other transfer of the tape; whether a recapture helps is unknown")
    results, actions = [], []
    report = progress_reporter(len(events))
    for i, ev in enumerate(events, 1):
        report(i - 1)
        t0, t1 = float(ev["start_secs"]), float(ev["end_secs"])
        kind = ev["type"]
        frame0 = int(ev.get("start_frame") or round(t0 * dv_fps))
        n = int(ev.get("frame_count") or 1)
        field, band = ev.get("field") or "", ev.get("hot_band")
        rows, damaged, place = "", None, ""
        if kind == "field" and band is not None:
            damaged = (band * band_rows, (band + 1) * band_rows - 1)
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"band {band + 1}/{args.bands} (rows {rows})"
        elif kind == "line" and ev.get("rows"):
            damaged = (int(ev["rows"][0]), int(ev["rows"][1]))
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"rows {rows}"
        elif kind == "band" and ev.get("n_bands"):
            nb, hb = int(ev["n_bands"]), int(ev.get("hot_band") or 0)
            damaged = band_rows_of(hb, nb, dv_h, crop_bottom)
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"band {hb + 1}/{nb} (rows {rows})"
        where = f"DV {hms(t0)} (frame {frame0}" + (f"-{frame0 + n - 1}" if n > 1 else "") + ")"
        if ev.get("cluster_count", 1) > 1:
            where += (f" -- strongest of {ev['cluster_count']} in "
                      f"{hms(ev['cluster_start_secs'])}-{hms(ev['cluster_end_secs'])}")
        span = (damaged[1] - damaged[0] + 1) if damaged else 480
        peak = float(ev.get("peak_value") or 0)
        top_line = damaged is not None and kind in ("field", "line") and damaged[0] <= 1 and span <= TOP_LINE_ROWS
        dv_note = (f"DV: {kind}, {n} frame(s), {place + ', ' if place else ''}peak {peak:.1f}")
        if top_line:
            action = "minor"
            what = (f"{where}: top line, rows {damaged[0]}-{damaged[1]} of the {field or '?'} field for {n} frame(s) "
                    f"at disparity {peak:.0f}; in the overscan, outside the visible picture")
            cmd = ""
        else:
            action = "recapture"
            what = (f"{where}: {kind}, {n} frame(s); source unknown -- a recapture may or may not be clean here; "
                    f"if not, {fallback_repair(kind, n, field, rows)}")
            cmd = (f"{repo}/dv/dv_replace_frames.sh --original {shlex.quote(dv)} "
                   f"--donor <recapture.dv> --glitch-time {hms(t0)} --mode video-only")
        r = {"match": None, "index": i, "dv_secs": t0, "dv_end_secs": t1, "type": kind,
             "start_frame": frame0, "frame_count": n, "rows": list(ev["rows"]) if ev.get("rows") else None,
             "peak_value": peak, "dvd_secs": None, "offset": None, "verdict": NOT_COMPARED, "alignment": "none",
             "dv": dv_note, "dvd": "", "field": ev.get("field"), "hot_band": band,
             "cluster": ev.get("cluster"), "break": None, "source": ev.get("source", ""),
             "scene_kept": ev.get("scene_kept")}
        r["shown_frame"] = shown_frame_or_none(dv, t0, dv_fps, n, None, (r["scene_kept"] or {}).get("frame"))
        stills = []
        if args.stills:
            title = [f"DV  {os.path.basename(dv)}     (no other transfer to compare)",
                     f"#{i}  {kind}  {where}  --  {NOT_COMPARED.upper()}",
                     dv_note,
                     "Look for the defect in the DV row. With one capture, whether the tape carries it cannot be told"]
            title += scene_kept_line(r)
            notes = {"recapture": "source unknown: a recapture may or may not help -- "
                                  f"if not, {fallback_repair(kind, n, field, rows, short=True)}",
                     "minor": "on the top line of the picture, in the overscan: nothing worth doing"}
            stills = write_stills(args.stills, i, kind, dv, None, t0, 0.0, dv_fps, 0.0, n, damaged, title,
                                  banner=action, banner_note=notes[action], tile_width=args.tile_width,
                                  keep_frame=(r["scene_kept"] or {}).get("frame"))
        r["severity"] = round(n * span * peak)
        r["top_line"] = bool(damaged and damaged[0] <= 1 and span <= 2)
        r["action"], r["command"], r["stills"] = action, cmd, stills
        results.append(r)
        actions.append((i, action, t0, frame0, n, kind, field, rows, what, cmd, stills))
        print(f"{i:>3}  {hms(t0):>12}  {kind:<12} {action:<9} {what}")
    if args.worklist:
        by_index = {r["index"]: r for r in results}
        queue = sorted(actions, key=lambda a: (by_index[a[0]]["top_line"], -by_index[a[0]]["severity"], a[0]))
        base = os.path.dirname(os.path.abspath(args.worklist))
        with open(args.worklist, "w", encoding="utf-8") as fh:
            fh.write("# Review queue: most severe first, top-line events last. No other transfer was compared,\n"
                     "# so the source of each defect is unknown.\n")
            fh.write("index\taction\tverdict\treview\tdv_time\tdv_frame\tframes\ttype\tfield\trows\tseverity"
                     "\tdvd_time\tsource\tcommand\tstills\tshown_frame\n")
            for idx, action, t, frame0, n, kind, field, rows, what, cmd, stills in queue:
                r = by_index[idx]
                rel = ";".join(os.path.relpath(p, base) for p in stills)
                fh.write(f"{idx}\t{action}\t{r['verdict']}\t\t{hms(t)}\t{frame0}\t{n}\t{kind}\t{field}\t{rows}\t"
                         f"{r['severity']}\t\t{r.get('source', '')}\t{cmd}\t{rel}\t{'' if r.get('shown_frame') is None else r['shown_frame']}\n")
        print(f"Worklist:  {args.worklist}")
    if args.alignment_out and os.path.exists(args.alignment_out):
        os.remove(args.alignment_out)            # no DVD, no alignment to propose
    if args.json:
        base = os.path.dirname(os.path.abspath(args.json))
        for r in results:
            r["stills"] = [os.path.relpath(p, base) for p in r.get("stills", [])]
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({"dv": dv, "dvd": None, "alignment": None, "stills_relative_to": base, "dv_fps": dv_fps,
                       "alignment_points_added": [], "alignment_points_judged": [],
                       "results": results, "clusters": []}, fh, indent=2)
            fh.write("\n")
        print(f"JSON:      {args.json}")
    return 0


REUSE_REACH = 15.0      # seconds either side of an event within which nothing may have changed to reuse its verdict
JUDGED_FIELDS = ("match", "dvd_secs", "offset", "verdict", "alignment", "alignment_held", "dv", "dvd", "break",
                 "measured", "shown_frame")


def judge_hash() -> str:
    """The code a verdict comes from: this file and every module of its own
    folder it has loaded (the detector, the frame reader, ...). A verdict
    judged by other code is never reused."""
    import hashlib
    h = hashlib.sha1()
    for f in judged_code_files():
        h.update(os.path.basename(f).encode())
        with open(f, "rb") as fh:
            h.update(fh.read())
    return h.hexdigest()


def judged_code_files() -> list[str]:
    """This file and every module of its own folder it imports, followed
    through their imports, read from the source -- the same set whatever
    else a caller has loaded."""
    import ast
    here = os.path.dirname(os.path.abspath(__file__))
    seen, todo = set(), [os.path.abspath(__file__)]
    while todo:
        f = todo.pop()
        if f in seen:
            continue
        seen.add(f)
        with open(f, encoding="utf-8") as fh:
            tree = ast.parse(fh.read())
        for node in ast.walk(tree):
            names = ([a.name for a in node.names] if isinstance(node, ast.Import)
                     else [node.module] if isinstance(node, ast.ImportFrom) and node.module and not node.level
                     else [])
            for n in names:
                cand = os.path.join(here, n.split(".")[0] + ".py")
                if os.path.isfile(cand):
                    todo.append(cand)
    return sorted(seen)


def media_id(path: str) -> list:
    """A file as judged: its path, inode, size, and modification and change
    times. A capture or DVD replaced at the same path is another file, even
    at the same size with its modification time carried across: a copy over
    it changes the change time, a new file the inode. The device number is
    left out -- a USB drive's can differ from one boot to the next, and the
    path already names the drive."""
    st = os.stat(path)
    return [os.path.abspath(path), st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]


def progress_reporter(total: int, every: float = 60.0):
    """A function to call before each event: about once a minute it prints to
    stderr how many of the `total` events are judged, so a long judging run
    shows where it is."""
    last = [time.monotonic()]

    def report(done: int) -> None:
        now = time.monotonic()
        if now - last[0] >= every:
            print(f"  judged {done} of {total} events", file=sys.stderr, flush=True)
            last[0] = now
    return report


def event_key(index: int, ev: dict) -> tuple:
    """An event as judged: its place in the list and everything the scan and
    the representatives recorded of it -- rows, bands, plane, field, peaks,
    the cluster it stands for -- but where it came from (`source`), which
    nothing judged rests on."""
    return (index, json.dumps({k: v for k, v in ev.items() if k != "source"}, sort_keys=True, default=str))


def unchanged_near(old: dict, new: dict, sign: int, a: float, b: float) -> bool:
    """Whether everything a verdict between DV times a and b rests on is the
    same in two judging runs: the drift model over [a, b] (two piecewise
    linear functions agree there when they agree at its ends and at every
    point of either inside), the alignment points and declined points within
    BLINK_REACH of it with all they record (a blink's trust, a contest), and
    the recording breaks reaching into it. `old` and `new` are
    {"model": alignment, "recorded": spans, "declined": points}."""
    om, nm = old["model"], new["model"]
    xs = {a, b} | {t for t, _ in dv_timeline_points(om, sign) + dv_timeline_points(nm, sign) if a <= t <= b}
    if any(abs(offset_for_dv(om, sign, x) - offset_for_dv(nm, sign, x)) > 1e-6 for x in xs):
        return False

    def near(points, model_sign):
        out = []
        for p in points:
            if "secs" not in p or "offset" not in p:
                continue
            t = float(p["secs"]) - float(p["offset"]) if model_sign > 0 else float(p["secs"])
            if a - BLINK_REACH <= t <= b + BLINK_REACH:
                out.append(json.dumps(p, sort_keys=True))
        return sorted(out)
    if near(om.get("offset_points") or [], sign) != near(nm.get("offset_points") or [], sign):
        return False
    if near(old["declined"], sign) != near(new["declined"], sign):
        return False

    def reaching(spans):
        return sorted((round(x, 4), round(y, 4)) for x, y in spans if x <= b + BLINK_REACH and y >= a - BLINK_REACH)
    return reaching(old["recorded"]) == reaching(new["recorded"])


def record_context(dv_fps: float, crop_bottom: int) -> dict:
    """What the detector's record decides for every event alike, as this run
    took it: the DV frame rate (frame numbers to times) and the head-switching
    lines left out of the bands (the DVD's band height)."""
    return {"dv_fps": float(dv_fps), "row_crop_bottom": int(crop_bottom)}


def previous_run(path: str | None, dv: str, dvd: str, args, context: dict) -> tuple[dict, dict, str] | None:
    """The last judging run of the same tape (its verdicts.json), when it may
    lend verdicts: the same code, the same DV and DVD files, every judging
    option and the same record_context. (its results by event_key, what they
    rested on, the folder their stills are in)."""
    if not path or not os.path.exists(path):
        return None
    try:
        with open(path, encoding="utf-8") as fh:
            prev = json.load(fh)
    except (OSError, ValueError):
        return None
    if (prev.get("judge_hash") != judge_hash() or prev.get("judging_options") != judging_options(args)
            or prev.get("media") != {"dv": media_id(dv), "dvd": media_id(dvd)}
            or prev.get("record_context") != context or "recorded_breaks" not in prev):
        return None
    by_key = {}
    for r in prev.get("results") or []:
        if r.get("event_key"):
            by_key[tuple(tuple(x) if isinstance(x, list) else x for x in r["event_key"])] = r
    rested = {"model": {"offset_points": prev.get("alignment_points_judged") or [],
                        "offset": prev.get("alignment_offset", 0.0)},
              "recorded": [tuple(x) for x in prev["recorded_breaks"]], "declined": prev.get("declined") or []}
    return by_key, rested, os.path.dirname(os.path.abspath(path))


def may_reuse(old: dict | None, rested: dict | None, now: dict, sign: int, t0: float, t1: float) -> bool:
    """Whether a previous verdict for this event (`old`, from previous_run,
    with what it `rested` on) stands: it was measured in full -- a verdict
    that a failed read cut short is measured again, however little else
    changed -- and nothing it rests on within REUSE_REACH has changed."""
    return bool(old) and old.get("measured") is True and rested is not None \
        and unchanged_near(rested, now, sign, t0 - REUSE_REACH, t1 + REUSE_REACH)


def copy_stills(paths: list[str] | None, out_dir: str, action: str, note: str) -> list[str]:
    """A reused verdict's stills, copied into this run's folder with their
    banner repainted for the action now proposed; [] when any is missing or
    a repaint fails, and the stills are drawn afresh. Every repaint is made
    on a staged copy beside its destination and the set is put in place only
    once all have succeeded, so a failure leaves every source as it was --
    one already in this folder included -- and nothing half carried over."""
    if not paths or not all(os.path.isfile(p) for p in paths):
        return []
    import shutil
    os.makedirs(out_dir, exist_ok=True)
    staged = []
    try:
        for p in paths:
            dst = os.path.join(out_dir, os.path.basename(p))
            stage = dst + ".staged.png"
            staged.append((stage, dst))
            shutil.copy2(p, stage)
            rebanner(stage, action, note)
    except ReadFailed as exc:
        for stage, _ in staged:
            if os.path.exists(stage):
                os.remove(stage)
        print(f"  [WARN] stills not carried over, drawn again: {exc}", file=sys.stderr)
        return []
    for stage, dst in staged:
        os.replace(stage, dst)
    return [dst for _, dst in staged]


# The options that name files rather than decide anything; the files
# themselves are compared by media_id and the alignment point by point.
NOT_JUDGING = {"events", "alignment", "dvd", "dv", "stills", "worklist", "json", "alignment_out", "declined",
               "previous", "decided"}       # the decisions choose which events are judged, not how


def judging_options(args) -> dict:
    """Every option a verdict or a still depends on."""
    return {k: v for k, v in sorted(vars(args).items()) if k not in NOT_JUDGING}


def thresholds_of(args) -> dict:
    return {k: getattr(args, k) for k in (
        "dvd_field_floor", "dvd_jump", "dvd_asym", "dvd_luma_dip", "dvd_flash", "dvd_ydif_floor", "dvd_ydif_jump",
        "dvd_line_floor", "dvd_line_jump", "dvd_line_rows", "dvd_whole_floor")}


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Judge each DV dropout event: listed with its stills, and -- when the tape has an "
                    "aligned DVD transfer -- decided as on the tape or that playback's alone.",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    parser.add_argument("--events", required=True, metavar="FILE",
                        help="events JSON from detect_dropouts.py --events-json")
    parser.add_argument("--alignment", metavar="FILE",
                        help="alignment.json for the DV/DVD pair; without it the events are judged from "
                             "the DV alone (verdict \"not compared\")")
    parser.add_argument("--dvd", metavar="FILE",
                        help="DVD .mpg (default: the alignment's DVD side)")
    parser.add_argument("--dv", metavar="FILE",
                        help="DV file (default: the events file's input)")
    parser.add_argument("--dvd-side", choices=("auto", "left", "right"), default="auto",
                        help="which alignment side is the DVD (default: auto)")
    parser.add_argument("--context", type=float, default=CONTEXT_DEFAULT,
                        help=f"seconds of window either side of an event "
                             f"(default: {CONTEXT_DEFAULT})")
    parser.add_argument("--search-frames", type=int, default=SEARCH_FRAMES_DEFAULT,
                        help=f"DVD frames searched either side of the mapped "
                             f"event (default: {SEARCH_FRAMES_DEFAULT})")
    parser.add_argument("--bands", type=int, default=10,
                        help="bands for the field measurement (default: 10; "
                             "use the detector's --field-bands value)")
    parser.add_argument("--dvd-field-floor", type=float, default=DVD_FIELD_FLOOR_DEFAULT,
                        help=f"field events: DVD band disparity must reach this "
                             f"(default: {DVD_FIELD_FLOOR_DEFAULT})")
    parser.add_argument("--dvd-jump", type=float, default=DVD_JUMP_DEFAULT,
                        help=f"field events: and be this x the band's window median "
                             f"(default: {DVD_JUMP_DEFAULT})")
    parser.add_argument("--dvd-asym", type=float, default=DVD_ASYM_DEFAULT,
                        help=f"field events: and one field's change be this x the "
                             f"other's (default: {DVD_ASYM_DEFAULT})")
    parser.add_argument("--dvd-luma-dip", type=float, default=DVD_LUMA_DIP_DEFAULT,
                        help=f"blank events: DVD luma dip below its median "
                             f"(default: {DVD_LUMA_DIP_DEFAULT})")
    parser.add_argument("--dvd-flash", type=float, default=DVD_FLASH_DEFAULT,
                        help=f"flash+blank events: DVD luma rise above its median "
                             f"(default: {DVD_FLASH_DEFAULT})")
    parser.add_argument("--dvd-ydif-floor", type=float, default=DVD_YDIF_FLOOR_DEFAULT,
                        help=f"corrupt/spike events: DVD YDIF peak must reach this "
                             f"(default: {DVD_YDIF_FLOOR_DEFAULT})")
    parser.add_argument("--dvd-line-floor", type=float, default=DVD_LINE_FLOOR_DEFAULT,
                        help=f"line events: DVD line disparity must reach this "
                             f"(default: {DVD_LINE_FLOOR_DEFAULT})")
    parser.add_argument("--dvd-line-jump", type=float, default=DVD_LINE_JUMP_DEFAULT,
                        help=f"line events: and be this x both the DVD frame's line median and "
                             f"that line's median across the window (default: {DVD_LINE_JUMP_DEFAULT})")
    parser.add_argument("--dvd-whole-floor", type=float, default=DVD_WHOLE_FLOOR_DEFAULT,
                        help=f"line events: a DVD frame whose median line disparity reaches this, "
                             f"and {DVD_WHOLE_JUMP:g}x the window's, has a field damaged throughout "
                             f"(default: {DVD_WHOLE_FLOOR_DEFAULT})")
    parser.add_argument("--dvd-line-rows", type=int, default=DVD_LINE_ROWS_DEFAULT,
                        help=f"line pairs searched either side of the DV's rows "
                             f"(default: {DVD_LINE_ROWS_DEFAULT})")
    parser.add_argument("--dvd-ydif-jump", type=float, default=DVD_YDIF_JUMP_DEFAULT,
                        help=f"and be this x its window median (default: {DVD_YDIF_JUMP_DEFAULT})")
    parser.add_argument("--min-correlation", type=float, default=0.35,
                        help="the aligned DVD frame must correlate at least this "
                             "with the DV frame beside the event, and beat frames "
                             "2 s away, or the pair is reported as misaligned "
                             "and the verdict withheld (default: 0.35)")
    parser.add_argument("--stills", metavar="DIR",
                        help="write a labelled PNG strip per event to DIR: DV frames "
                             "around the event above the DVD frames at the aligned "
                             "moments; field events also get a 2x strip of the hot band")
    parser.add_argument("--worklist", metavar="FILE",
                        help="write the actions as TSV (index, action, dv_time, "
                             "dv_frame, frames, type, field, rows, command, stills)")
    parser.add_argument("--include-same-picture", action="store_true",
                        help="list, act on and draw stills for events the DVD shows the same pictures for "
                             "(by default they are counted and set aside: the detector flagged the footage itself)")
    parser.add_argument("--all-events", action="store_true",
                        help="classify every event instead of one representative "
                             "per line cluster, and give each dense stretch a verdict "
                             "from the balance of its events (a DVD window per event)")
    parser.add_argument("--decided", metavar="FILE",
                        help="the review's decisions on this tape (JSON: [{frame, frames, type, marks}]): a "
                             "decided event is judged on its own, inside a cluster or not, and a cluster whose "
                             "decided event was acted on (splice, recapture, repair) has every event judged")
    parser.add_argument("--json", metavar="FILE", help="write the verdicts as JSON")
    parser.add_argument("--tile-width", type=int, default=TILE_WIDTH_DEFAULT, metavar="PX",
                        help=f"width of each frame tile in the whole-frame stills (default: {TILE_WIDTH_DEFAULT}, "
                             f"seven tiles to a 4K screen)")
    parser.add_argument("--alignment-out", metavar="FILE",
                        help="write the alignment the events were judged against: the file given with a "
                             "point added at each anchor of a real break that its drift model misses by "
                             "more than two frames (the archive copy is not touched)")
    parser.add_argument("--declined", metavar="FILE",
                        help="the pair's declined.json: points a reviewer turned down, which are "
                             "neither added to the model nor proposed again; an event judged on DVD "
                             "by a match at a declined offset is inconclusive instead")
    parser.add_argument("--previous", metavar="FILE",
                        help="the tape's last verdicts.json: an event judged there by the same code, "
                             "with nothing it rests on changed within 15 s (drift model, alignment and "
                             "declined points, recording breaks), keeps its verdict and stills")
    parser.add_argument("-V", "--version", action="version",
                        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    dd.require_tools("ffmpeg", "ffprobe")
    with open(args.events, encoding="utf-8") as fh:
        record = json.load(fh)
    alignment = None
    if args.alignment:
        with open(args.alignment, encoding="utf-8") as fh:
            alignment = json.load(fh)
    declined = []
    if args.declined:
        # Judging without the reviewer's declines would put a rejected anchor
        # back into the model and leave a verdict resting on a rejected match,
        # with nothing to show for it; an unreadable record stops the run.
        declined_record, complaint = load_declined(args.declined)
        if complaint:
            sys.exit(f"[ERROR] {args.declined}: {complaint}; cannot judge without the reviewer's "
                     f"declines -- fix the file, or move it aside to judge as if nothing were declined")
        declined = [r.get("point", r) for r in (declined_record or {}).get("points") or []]
    dv = args.dv or record.get("input")
    if not dv or not os.path.isfile(dv):
        sys.exit(f"[ERROR] DV file not found: {dv}")
    decided = []
    if args.decided:
        with open(args.decided, encoding="utf-8") as fh:
            decided = json.load(fh)
    if alignment is None:
        return judge_without_dvd(args, record, representatives(record, args.all_events, dv_scene_test(dv), decided), dv)
    dvd_path, sign = resolve_dvd(alignment, args.dvd_side)
    dvd = args.dvd or str(dvd_path)
    if not os.path.isfile(dvd):
        sys.exit(f"[ERROR] DVD file not found: {dvd}")
    events = representatives(record, args.all_events, dv_scene_test(dv), decided)
    clusters = record.get("clusters") or []

    dv_fps = float(record.get("fps") or dd.probe_fps(dv))
    dvd_fps = dd.probe_fps(dvd)
    dvd_t0 = probe_start_time(dvd)
    cover = dvd_coverage(dvd, dvd_t0)
    dvd_w, dvd_h = dimensions(dvd)
    # The detector lays its bands over the height it measured -- the picture
    # less the head-switching lines at the bottom -- so the DVD is divided
    # the same way, by what that scan recorded rather than by this tool's
    # own default.
    crop_bottom = record.get("row_crop_bottom")
    crop_bottom = dd.ROW_CROP_BOTTOM_DEFAULT if crop_bottom is None else max(0, int(crop_bottom))
    dvd_band_h = max(0, dvd_h - crop_bottom) // args.bands

    print(f"DV:        {dv}")
    print(f"DVD:       {dvd}  (alignment {'left' if sign > 0 else 'right'} side; "
          f"DVD = DV {'+' if sign > 0 else '-'} offset; start time {dvd_t0:.3f}s; "
          f"frames from {hms(cover[0])} to {hms(cover[1])})")
    print(f"Events:    {len(events)}  from {args.events}")
    print("Verdicts:  on DVD = the DVD shows the same signature (tape damage); "
          "DV only = nothing there (recapture candidate); "
          "same picture = the same frames on both (not a loss)")
    # The break anchors first. Found on the pictures either side of a
    # whole-frame event, they do not depend on the drift model, and the
    # points they add go into the model before any event is judged: a line
    # or field event between a break and the model's next point, minutes
    # away, is then mapped by the step at the break rather than by the ramp
    # interpolated across it, which its search window of a few frames would
    # miss. The anchored copy is what --alignment-out writes.
    # The break anchors and which events the DVD covers, settled together
    # (settle_coverage): the anchors move the model, the model decides what
    # is covered, and only a covered event's break may add an anchor. The
    # judging below maps every event on the settled model, so an event is
    # judged against the DVD exactly when its mapped moment is inside it.
    def analyse(i: int, ev: dict, off: float):
        t0, t1 = float(ev["start_secs"]), float(ev["end_secs"])
        take_failures()
        try:
            got = break_analysis(dv, dvd, ev, t0 + sign * off, t1 + sign * off, dv_fps, dvd_t0)
        except Exception as exc:  # judged with the event below
            return exc
        # An analysis a failed read took part in is no analysis: it adds no
        # anchor to the model and no recording break, and its event is
        # judged inconclusive below.
        failed = take_failures()
        return ReadFailed(f"{failed} read(s) failed in the break analysis") if failed else got

    alignment, anchor_points, breaks, outside = settle_coverage(events, alignment, sign, cover, dv_fps,
                                                               declined, analyse)
    if anchor_points:
        print(f"Alignment: {len(anchor_points)} point(s) added at break anchors before the events are judged")
    print()
    print(f"{'#':>3}  {'DV time':>12}  {'type':<12} {'DVD time':>12}  verdict")
    print("-" * 80)

    # The recording breaks this run found, which a blink on the far side of
    # cannot vouch across (blink_checked).
    recorded = break_spans([{"break": b[2]} for b in breaks.values() if not isinstance(b, Exception)], dv_fps)
    context = record_context(dv_fps, crop_bottom)
    previous = previous_run(args.previous, dv, dvd, args, context)
    now = {"model": alignment, "recorded": recorded, "declined": declined}
    reused = 0
    results = []
    report = progress_reporter(len(events))
    for i, ev in enumerate(events, 1):
        report(i - 1)
        t0, t1 = float(ev["start_secs"]), float(ev["end_secs"])
        key = event_key(i, ev)
        old = previous[0].get(key) if previous else None
        if may_reuse(old, previous[1] if previous else None, now, sign, t0, t1):
            # Judged before against the same model, points and breaks
            # here: the verdict and its stills carry over unmeasured.
            r = {k: old.get(k) for k in JUDGED_FIELDS}
            r.update({"index": i, "dv_secs": t0, "dv_end_secs": t1, "type": ev["type"],
                      "start_frame": int(ev.get("start_frame") or round(t0 * dv_fps)),
                      "frame_count": int(ev.get("frame_count") or 1),
                      "rows": list(ev["rows"]) if ev.get("rows") else None,
                      "peak_value": float(ev.get("peak_value") or 0), "field": ev.get("field"),
                      "hot_band": ev.get("hot_band"), "cluster": ev.get("cluster"), "source": ev.get("source", ""),
                      "scene_kept": ev.get("scene_kept"), "event_key": key,
                      "_reused": [os.path.join(previous[2], p) for p in old.get("stills") or []
                                  if "_donor" not in os.path.basename(p)]})
            results.append(r)
            reused += 1
            print(f"{i:>3}  {hms(t0):>12}  {ev['type']:<12} {hms(r['dvd_secs']):>12}  {r['verdict']} (as before)")
            continue
        off = offset_for_dv(alignment, sign, t0)
        d0 = t0 + sign * off
        d1 = t1 + sign * off
        kind = ev["type"]
        if i in outside:
            # The DVD transfer does not reach this moment: there is nothing
            # to compare, and a measurement would read the frames nearest its
            # end or start -- another moment -- and call the event absent.
            detail = (f"outside the DVD transfer: it maps to DVD {hms(d0)}, and the DVD's frames run from "
                      f"{hms(cover[0])} to {hms(cover[1])}; whether the tape carries it cannot be told")
            results.append({
                "match": None, "index": i, "dv_secs": t0, "dv_end_secs": t1, "type": kind,
                "start_frame": int(ev.get("start_frame") or round(t0 * dv_fps)),
                "frame_count": int(ev.get("frame_count") or 1),
                "rows": list(ev["rows"]) if ev.get("rows") else None,
                "peak_value": float(ev.get("peak_value") or 0),
                "dvd_secs": d0, "offset": off, "verdict": NOT_COMPARED, "alignment": "none",
                "dv": f"DV: {kind}, {int(ev.get('frame_count') or 1)} frame(s), "
                      f"peak {float(ev.get('peak_value') or 0):.1f}",
                "dvd": detail, "field": ev.get("field"), "hot_band": ev.get("hot_band"),
                "cluster": ev.get("cluster"), "break": None, "source": ev.get("source", ""),
                # Nothing was measured: the next run settles it again, which
                # costs no reading of either transfer.
                "scene_kept": ev.get("scene_kept"), "event_key": key, "measured": False,
            })
            print(f"{i:>3}  {hms(t0):>12}  {kind:<12} {hms(d0):>12}  not compared -- {detail}")
            continue
        # Seek half a second early: the seek may land late, and the window is
        # then cut to the mapped time by timestamp.
        pad = args.search_frames / dvd_fps
        dvd_start = max(0.0, d0 - args.context - pad - 0.5)
        dvd_dur = (d1 - d0) + 2 * args.context + 2 * pad + 1.0
        anchors = None
        complete = True         # every read this verdict rests on succeeded
        take_failures()
        match: dict = {}        # where the DVD's matching defect was found, and whether it stands alone
        try:
            pts: list[float] = []
            if kind == "field":
                band = int(ev.get("hot_band") or 0)
                dvdb = dd.run_field_disparity_bands(dvd, f"{dvd_start:.3f}", f"{dvd_dur:.3f}",
                                                    dvd_w, dvd_h, dvd_band_h, args.bands,
                                                    fps=dvd_fps, progress_interval=10**9,
                                                    pts_out=pts)
                dvd_lo, dvd_hi = frame_range(pts, dvd_t0, d0, d1, args.search_frames)
                centre = (dvd_lo + dvd_hi) // 2
                verdict, detail = field_verdict(dvdb, band, dvd_lo, dvd_hi, args, centre, match)
                dv_note = (f"DV: {ev.get('field') or '?'} lines, band {band + 1}/{ev.get('n_bands')}, "
                           f"peak disparity {float(ev.get('peak_value') or 0):.1f}")
            elif kind == "band":
                # The detector counts bands rather than rows, so that a
                # capture of another height reads the same. The DVD is
                # measured the same way over the same window: the whole-frame
                # rule cannot stand in, because a band a tenth of the picture
                # high barely moves the frame's mean.
                nb = int(ev.get("n_bands") or 0) or 1
                hb = int(ev.get("hot_band") or 0)
                band_h = max(2, (dvd_h - crop_bottom) // nb)
                dvdb = dd.run_signalstats_bands(dvd, f"{dvd_start:.3f}", f"{dvd_dur:.3f}",
                                                dvd_w, band_h, nb, fps=dvd_fps,
                                                progress_interval=10**9, pts_out=pts)
                dvd_lo, dvd_hi = frame_range(pts, dvd_t0, d0, d1, args.search_frames)
                verdict, detail = band_verdict(dvdb, hb, dvd_lo, dvd_hi, (dvd_lo + dvd_hi) // 2, match)
                dv_note = (f"DV: band {hb + 1}/{nb} ({100 * hb / nb:.0f}-{100 * (hb + 1) / nb:.0f}% down "
                           f"the picture), {ev.get('frame_count')} frame(s), peak row difference "
                           f"{float(ev.get('peak_value') or 0):.1f}")
            elif kind == "line" and ev.get("rows"):
                verdict, detail = line_verdict(dvd, dvd_start, dvd_dur, dvd_t0, d0, d1,
                                               tuple(ev["rows"]), args.search_frames, args, match)
                # The DV's chroma rule let this line through, and everything
                # above measured grey. A colour defect is invisible to that,
                # so "nothing there" is not a finding -- ask the DVD's own
                # colour, and where that cannot answer either, say so.
                if ev.get("plane") == "chroma" and verdict != "on DVD":
                    cv, cdetail = chroma_verdict(dvd, dvd_start, dvd_dur, dvd_t0, d0, d1,
                                                 tuple(ev["rows"]), args.search_frames)
                    detail = f"{detail}; {cdetail}"
                    verdict = cv
                    if cv != "on DVD":
                        match.clear()      # nothing was matched: no landmark for the alignment
                dv_note = (f"DV: {ev.get('field') or '?'} field, rows {ev['rows'][0]}-{ev['rows'][1]}, "
                           f"luma disparity {float(ev.get('peak_value') or 0):.1f}, "
                           f"chroma {float(ev.get('min_value') or 0):.1f}")
            else:
                y2, d2s = dd.run_signalstats(dvd, f"{dvd_start:.3f}", f"{dvd_dur:.3f}",
                                             dvd_fps, progress_interval=10**9, pts_out=pts)
                dvd_lo, dvd_hi = frame_range(pts, dvd_t0, d0, d1, args.search_frames)
                verdict, detail = whole_frame_verdict(kind, y2, d2s, dvd_lo, dvd_hi, args)
                dv_note = (f"DV: {ev.get('frame_count')} frame(s), peak {float(ev.get('peak_value') or 0):.1f}, "
                           f"min {float(ev.get('min_value') or 0):.1f}")
                # Anchored on the good pictures either side, which decides
                # a signal loss or a recording break whatever the model
                # says about the moments in between.
                if isinstance(breaks[i], Exception):
                    raise breaks[i]
                bverdict, bdetail, anchors = breaks[i]
                detail = f"{detail}; {bdetail}"
                if bverdict in ("on DVD", "DV only"):
                    verdict = bverdict                  # a signal loss, decided by the pictures either side
                elif bverdict == "same picture" and (verdict != "on DVD" or kind in ("blank", "flash+blank")):
                    # The same frames on both transfers. For a blank that
                    # outranks a measured dip: dark pictures on both sides
                    # are the footage (a cut, a hand over the lens); a real
                    # shared blank has flat frames, which never match. For
                    # corruption the measured signature stands: the same
                    # corrupt frame on both is the tape's.
                    verdict = "same picture"
        except Exception as exc:  # a window that cannot be read is a verdict, not a crash
            verdict, detail, dv_note = "inconclusive", f"measurement failed: {exc}", ""
            complete = False
        try:
            align, corr_note, held = alignment_check(dv, dvd, t0, d0, dv_fps, args.min_correlation)
        except Exception as exc:
            align, corr_note, held = "unchecked", f"alignment check failed: {exc}", ()
            complete = False
        # A verdict is made from what was read, or not at all: where any read
        # failed -- raised, or caught on the way -- the event is inconclusive,
        # matched nothing (so it adds no point to the alignment) and is
        # measured again by the next run.
        failed = take_failures()
        if failed or not complete:
            if failed:
                detail += f"; {failed} read(s) failed: not judged on what is missing"
            elif verdict != "inconclusive":
                detail += "; a read failed: not judged on what is missing"
            verdict, complete, anchors = "inconclusive", False, None
            match.clear()
        if anchors:
            # The good pictures either side of the event were found on the
            # DVD: the correspondence is established there, whatever the
            # drift model's moments a second away say.
            align = "ok"
            corr_note += (f"; anchored: offset DVD-DV {anchors['offset_before']:+.3f} s before the event, "
                          f"{anchors['offset_after']:+.3f} s after (model {d0 - t0:+.3f} s)")
        if verdict == "on DVD" and match_was_declined(match, t0, d0, sign, dv_fps, declined):
            verdict = "inconclusive"
            detail += (f"; the DVD defect it matched is {int(match['offset_frames']):+d} frame(s) from the "
                       f"model, at an offset a reviewer declined: not taken as the same moment")
            match.clear()
        if align == "misaligned" and blink_checked(alignment, sign, t0, dv_fps, recorded):
            # The pictures a second either side did not match -- a cut, a
            # pan, a flash -- but a blink measured the alignment here.
            align = "ok"
            corr_note += "; the alignment here was measured by a blink, which settles it"
        if align == "misaligned" and complete:
            verdict = "misaligned"
        meaning = {"on DVD": "on DVD -- tape damage; recapture will not help",
                   "same picture": "same picture -- the DVD shows the same frames; not a loss",
                   "DV only": "DV only -- recapture candidate",
                   "inconclusive": "inconclusive -- check with dual_compare.sh",
                   "misaligned": "misaligned -- the alignment does not hold here; check with dual_compare.sh"}[verdict]
        if align == "partial":
            meaning += " [alignment holds on one side only]"
        print(f"{i:>3}  {hms(t0):>12}  {kind:<12} {hms(d0):>12}  {meaning}")
        print(f"     {dv_note}")
        print(f"     {detail}")
        print(f"     {corr_note}")
        if match:
            match["dvd_secs"] = d0 + match["offset_frames"] / dv_fps
            # The frame the measurement matched, by its own timestamp. The
            # still would otherwise seek to the mapped moment and take the
            # nearest frame, which is the other one whenever the mapped
            # moment falls between two -- the row would then show a clean
            # frame beside the DV's damaged one and read as DV only.
            try:
                centre = (dvd_lo + dvd_hi) // 2
                match["dvd_frame_secs"] = pts[centre + match["offset_frames"]] - dvd_t0
            except (IndexError, NameError, TypeError):
                pass
        results.append({
            "match": match or None,
            "index": i, "dv_secs": t0, "dv_end_secs": t1, "type": kind,
            "start_frame": int(ev.get("start_frame") or round(t0 * dv_fps)),
            "frame_count": int(ev.get("frame_count") or 1),
            "rows": list(ev["rows"]) if ev.get("rows") else None,
            "peak_value": float(ev.get("peak_value") or 0),
            "dvd_secs": d0, "offset": off, "verdict": verdict, "alignment": align,
            # The sides the picture check held on, whatever an anchor or a
            # blink made of `alignment` after it.
            "alignment_held": list(held),
            "dv": dv_note, "dvd": detail, "field": ev.get("field"), "hot_band": ev.get("hot_band"),
            "cluster": ev.get("cluster"), "break": anchors, "source": ev.get("source", ""),
            "scene_kept": ev.get("scene_kept"), "event_key": key,
            "measured": complete and take_failures() == 0,
        })
    if previous:
        print(f"Reused:    {reused} of {len(events)} verdict(s) from the last run: nothing they rest on changed")

    counts = {}
    for r in results:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    print()
    print("Summary:   " + ", ".join(f"{v} {k}" for k, v in counts.items()) if counts else "Summary:   no events")

    # With every event judged, each dense stretch gets a verdict of its own
    # from the balance of its events' verdicts: a patch of damaged tape
    # drops out on the DVD too, at the same frames (the damage is fixed on
    # the tape), while a playback fault is the DV's alone.
    cluster_rows = []
    if clusters and args.all_events:
        by_cluster: dict[int, list[dict]] = {}
        for r in results:
            if r["cluster"] is not None:
                by_cluster.setdefault(r["cluster"], []).append(r)
        for ci in sorted(by_cluster):
            rs = by_cluster[ci]
            if len(rs) < 3:
                continue
            on = sum(1 for r in rs if r["verdict"] == "on DVD")
            only = sum(1 for r in rs if r["verdict"] == "DV only")
            judged = on + only
            if judged and on >= 2 * judged / 3:
                cv = "tape region: recapture will not help"
            elif judged and only >= 2 * judged / 3:
                cv = "playback: recapture candidate"
            else:
                cv = "mixed: look at the stills"
            c = clusters[ci]
            cluster_rows.append({"cluster": ci, "start_secs": c["start_secs"], "end_secs": c["end_secs"],
                                 "events": len(rs), "on_dvd": on, "dv_only": only,
                                 "other": len(rs) - judged, "verdict": cv})
        if cluster_rows:
            print()
            print("Dense stretches (every event judged)")
            print("  span                         events  on DVD  DV only  other  verdict")
            for c in cluster_rows:
                print(f"  {hms(c['start_secs'])}-{hms(c['end_secs'])}  {c['events']:>6}  {c['on_dvd']:>6}  "
                      f"{c['dv_only']:>7}  {c['other']:>5}  {c['verdict']}")

    # ---- Actions: what each verdict means you should run next -------------
    # dual_compare.sh resumes the pair's own session (the alignment's
    # survey_dir when recorded, else the directory the alignment file is in)
    # and starts on the left-hand file's timeline, which here is the DVD.
    session = alignment.get("survey_dir") or os.path.dirname(os.path.abspath(args.alignment))
    left = alignment.get("left_file", dvd)
    right = alignment.get("right_file", dv)
    repo = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
    band_rows = (dvd_h - crop_bottom) // args.bands
    # Events the DVD shows the same pictures for are the detector flagging
    # the footage itself; unless asked, they are counted and set aside --
    # no action, no still, no worklist row -- and stay in the JSON.
    # The frame each event's still shows large, recorded for every verdict
    # (blinks centre on it), whether or not the event gets a still here.
    for r in results:
        if r.get("shown_frame") is None:      # not judged before, or not read then
            n_ev = int(r.get("frame_count") or 1)
            r["shown_frame"] = shown_frame_or_none(dv, r["dv_secs"], dv_fps, n_ev, r.get("break"),
                                                   (r.get("scene_kept") or {}).get("frame"))
    set_aside = [r for r in results if r["verdict"] == "same picture" and not args.include_same_picture]
    for r in set_aside:
        r["action"], r["command"], r["stills"], r["severity"], r["top_line"] = "dismiss", "", [], 0, False
    if set_aside:
        print(f"Set aside: {len(set_aside)} event(s) the DVD shows the same pictures for "
              f"(--include-same-picture lists them)")
    actions = []
    for r in results:
        if r in set_aside:
            continue
        ev = events[r["index"] - 1]
        frame0 = int(ev.get("start_frame") or round(r["dv_secs"] * dv_fps))
        n = int(ev.get("frame_count") or 1)
        kind, verdict = r["type"], r["verdict"]
        field, band = r.get("field") or "", r.get("hot_band")
        # The damaged rows: a field event's hottest band, a line event's
        # measured rows. The rows still shows them magnified and marked.
        rows, damaged, place = "", None, ""
        if kind == "field" and band is not None:
            damaged = (band * band_rows, (band + 1) * band_rows - 1)
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"band {band + 1}/{args.bands} (rows {rows})"
        elif kind == "line" and ev.get("rows"):
            damaged = (int(ev["rows"][0]), int(ev["rows"][1]))
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"rows {rows}"
        elif kind == "band" and ev.get("n_bands"):
            # The rows the detector's band comes to on this picture, so the
            # still can mark them for the eye that has to settle it.
            nb, hb = int(ev["n_bands"]), int(ev.get("hot_band") or 0)
            damaged = band_rows_of(hb, nb, dvd_h, crop_bottom)
            rows = f"{damaged[0]}-{damaged[1]}"
            place = f"band {hb + 1}/{nb} (rows {rows})"
        where = f"DV {hms(r['dv_secs'])} (frame {frame0}" + (f"-{frame0 + n - 1}" if n > 1 else "") \
            + f"), DVD {hms(r['dvd_secs'])}"
        if r["alignment"] == "partial":
            where += " [alignment holds on one side of the event only]"
        if ev.get("cluster_count", 1) > 1:
            where += (f" -- strongest of {ev['cluster_count']} in "
                      f"{hms(ev['cluster_start_secs'])}-{hms(ev['cluster_end_secs'])}")
        span = (damaged[1] - damaged[0] + 1) if damaged else 480
        peak = float(ev.get("peak_value") or 0)
        top_line = damaged is not None and kind in ("field", "line") and damaged[0] <= 1 and span <= TOP_LINE_ROWS
        if top_line and verdict in ("on DVD", "DV only", "inconclusive", NOT_COMPARED):
            # The first lines of the picture lie in the overscan, outside
            # what a television shows, so a defect there is invisible by
            # construction whichever transfer has it. Size alone decides
            # nothing else: a two-line flash in a still scene is seen, a
            # strong hairline on siding in a pan is not.
            action = "minor"
            side = {"on DVD": "on the tape", "DV only": "this playback's alone",
                    "inconclusive": "on the tape or not, undecided",
                    NOT_COMPARED: "outside the DVD transfer, so on the tape or not, unknown"}[verdict]
            what = (f"{where}: top line, rows {damaged[0]}-{damaged[1]} of the {field or '?'} field for "
                    f"{n} frame(s) at disparity {peak:.0f}, {side}; in the overscan, outside the visible picture")
            cmd = ""
        elif verdict == "on DVD" and kind in ("field", "line") and n <= REPAIR_MAX_FRAMES and place:
            action = "repair"
            what = (f"{where}: single-field fill, {field or '?'} lines, {place}; "
                    f"the same field is damaged on the tape, so fill it from the neighbouring frames"
                    + (f" ({n} consecutive frames: each from the nearest clean ones)" if n > 1 else ""))
            cmd = ""
        elif verdict == "on DVD":
            action = "accept"
            what = f"{where}: {kind}, {n} frame(s), on the tape; a recapture cannot help, an edit could"
            cmd = ""
        elif verdict == "same picture":
            action = "dismiss"
            what = f"{where}: {kind}, {n} frame(s), the same pictures on both transfers; not a defect"
            cmd = ""
        elif verdict == NOT_COMPARED:
            # As on a tape with no DVD at all: a recapture is offered, its
            # outcome unknown in advance.
            action = "recapture"
            what = (f"{where}: {kind}, {n} frame(s); outside the DVD transfer, so its source is unknown -- "
                    f"a recapture may or may not be clean here; if not, {fallback_repair(kind, n, field, rows)}")
            cmd = (f"{repo}/dv/dv_replace_frames.sh --original {shlex.quote(dv)} "
                   f"--donor <recapture.dv> --glitch-time {hms(r['dv_secs'])} --mode video-only")
        elif verdict == "DV only":
            action = "recapture"
            what = (f"{where}: {kind}, {n} frame(s), absent from the DVD, so a recapture may be clean here; "
                    f"if not, {fallback_repair(kind, n, field, rows)}")
            cmd = (f"{repo}/dv/dv_replace_frames.sh --original {shlex.quote(dv)} "
                   f"--donor <recapture.dv> --glitch-time {hms(r['dv_secs'])} --mode video-only")
        else:
            action = "inspect"
            what = f"{where}: {verdict}, {kind}, {n} frame(s); look at both captures together"
            cmd = (f"{repo}/compare/dual_compare.sh --resume {shlex.quote(session)} "
                   f"--start {hms(max(0.0, r['dvd_secs'] - 3.0))[:8]} {shlex.quote(left)} {shlex.quote(right)}")
        stills = []
        if args.stills:
            look = {"on DVD": "Look for the same defect in the DVD row: the tape carries it",
                    "same picture": "The DVD row shows the same pictures as the DV row: what the detector flagged is the footage itself",
                    "DV only": "Look for the defect in the DV row and its absence from the DVD row: this playback's alone",
                    "inconclusive": "Something is there on the DVD but short of the signature: compare the two rows",
                    "misaligned": "The DVD row may not be the same moment: the alignment does not hold here",
                    NOT_COMPARED: "The DVD transfer does not reach this moment: there is no DVD row to compare, "
                                  "so whether the tape carries it cannot be told"}[verdict]
            if r["alignment"] == "partial":
                look += (". The alignment holds on one side of the event only (a recording break?): "
                         "check that the DVD row is the same moment")
            title = [f"DV  {os.path.basename(dv)}     DVD  {os.path.basename(dvd)}",
                     f"#{r['index']}  {kind}  {where}  --  {verdict.upper()}",
                     r["dv"] + "   |   " + r["dvd"],
                     look] + scene_kept_line(r)
            notes = {"recapture": ("outside the DVD: source unknown, a recapture may or may not help -- "
                                   if verdict == NOT_COMPARED else
                                   "DV only: this playback's alone; a recapture may be clean here -- ")
                                  + f"if not, {fallback_repair(kind, n, field, rows, short=True)}",
                     "repair": "on the tape, one field: fill it from the neighbouring frames",
                     "inspect": "undecided: compare the two rows",
                     "accept": "on the tape, whole frame: a recapture cannot help",
                     "dismiss": "the same pictures on both transfers: not a defect",
                     "minor": "on the top line of the picture, in the overscan: nothing worth doing"}
            shown = (r.get("match") or {}).get("dvd_frame_secs", r["dvd_secs"])
            stills = copy_stills(r.pop("_reused", None), args.stills, action, notes.get(action, ""))
        if args.stills and not stills:
            stills = write_stills(args.stills, r["index"], kind, dv, dvd, r["dv_secs"], shown,
                                  dv_fps, dvd_t0, n, damaged, title, anchors=r.get("break"),
                                  banner=action, banner_note=notes.get(action, ""),
                                  tile_width=args.tile_width, keep_frame=(r.get("scene_kept") or {}).get("frame"))
        # Severity orders the review queue: frames x rows x peak, a whole-
        # frame event counting the full height. Events on the top line of
        # the picture, in the overscan and beyond what the DVD can show,
        # go last whatever their numbers.
        r["severity"] = round(n * span * float(ev.get("peak_value") or 0))
        r["top_line"] = bool(damaged and damaged[0] <= 1 and span <= 2)
        r["action"], r["command"], r["stills"] = action, cmd, stills
        actions.append((r["index"], action, r["dv_secs"], frame0, n, kind, field, rows, what, cmd, stills))

    if actions:
        print()
        print("Actions")
        for idx, action, t, frame0, n, kind, field, rows, what, cmd, stills in actions:
            print(f"  {action:<9} #{idx:<3} {what}")
            if cmd:
                print(f"            {cmd}")
            for pth in stills:
                print(f"            stills: {pth}")
        repairs = [a for a in actions if a[1] == "repair"]
        if repairs:
            print()
            print("  A repair fills the damaged field of the frame from the same field of the")
            print("  neighbouring frames, motion-aligned, and splices the re-encoded frame's video")
            print("  blocks into a copy of the DV with dv/dv_replace_frames.py; the procedure is")
            print("  recorded in the tape's dv-repair_<timestamp>/ directory from the first such repair.")
    # The worklist is the review queue: one row per event in the order they
    # deserve attention, with an empty review column for the human verdict.
    # Still paths are relative to the worklist's own directory, so the
    # results stay usable when the directory is moved or copied.
    if args.worklist:
        by_index = {r["index"]: r for r in results}
        queue = sorted(actions, key=lambda a: (by_index[a[0]]["top_line"], -by_index[a[0]]["severity"], a[0]))
        base = os.path.dirname(os.path.abspath(args.worklist))
        with open(args.worklist, "w", encoding="utf-8") as fh:
            fh.write("# Review queue: most severe first, top-line events last. Fill in review after looking at\n"
                     "# the stills: " + " | ".join(REVIEW_VERDICTS) + "\n")
            fh.write("index\taction\tverdict\treview\tdv_time\tdv_frame\tframes\ttype\tfield\trows\tseverity"
                     "\tdvd_time\tsource\tcommand\tstills\tshown_frame\n")
            for idx, action, t, frame0, n, kind, field, rows, what, cmd, stills in queue:
                r = by_index[idx]
                rel = ";".join(os.path.relpath(p, base) for p in stills)
                fh.write(f"{idx}\t{action}\t{r['verdict']}\t\t{hms(t)}\t{frame0}\t{n}\t{kind}\t{field}\t{rows}\t"
                         f"{r['severity']}\t{hms(r['dvd_secs'])}\t{r.get('source', '')}\t{cmd}\t{rel}"
                         f"\t{'' if r.get('shown_frame') is None else r['shown_frame']}\n")
        print(f"Worklist:  {args.worklist}")
    added = []
    if args.alignment_out:
        # The break anchors were found before the events were judged; a
        # defect the DVD carries can only be matched by judging it, so the
        # anchors it offers are gathered here, once every verdict is in.
        # They improve the next run rather than this one, which is what the
        # alignment update is for.
        updated, defect_points = alignment_with_anchors(alignment, sign, results, dv_fps, declined)
        added = anchor_points + defect_points
        print()
        if not added:
            # Nothing to install: no file, so a directory of updates holds
            # only alignments that differ from the archive's.
            if os.path.exists(args.alignment_out):
                os.remove(args.alignment_out)
            print("Alignment: no break anchor the model misses; nothing to add")
        else:
            with open(args.alignment_out, "w", encoding="utf-8") as fh:
                json.dump(updated, fh, indent=2)
                fh.write("\n")
            print(f"Alignment: {args.alignment_out}  ({len(added)} point(s) added: "
                  f"{len(anchor_points)} at break anchors, {len(defect_points)} at defects the DVD carries)")
        for a in added:
            print(f"  #{a['event']:<3} {a['which']:<6} DV {hms(a['dv_secs'])}  DVD {hms(a['dvd_secs'])}  "
                  f"offset {a['offset']:+.3f} s  (model had {a['model']:+.3f})")
    if args.json:
        base = os.path.dirname(os.path.abspath(args.json))
        for r in results:
            r.pop("_reused", None)
            r["stills"] = [os.path.relpath(p, base) for p in r.get("stills", [])]
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({"dv": dv, "dvd": dvd, "alignment": os.path.abspath(args.alignment),
                       # What a later run needs to tell which verdicts it may reuse.
                       "judge_hash": judge_hash(), "alignment_offset": alignment.get("offset", 0.0),
                       "judging_options": judging_options(args), "media": {"dv": media_id(dv), "dvd": media_id(dvd)},
                       "record_context": context, "recorded_breaks": recorded, "declined": declined, "tile_width": args.tile_width,
                       "include_same_picture": bool(args.include_same_picture),
                       "stills_relative_to": base,
                       "dv_fps": dv_fps, "alignment_points_added": added,
                       # The model every verdict above was judged with: the
                       # file's points and this run's break anchors.
                       "alignment_points_judged": alignment.get("offset_points") or [],
                       "thresholds": thresholds_of(args),
                       "results": results, "clusters": cluster_rows}, fh, indent=2)
            fh.write("\n")
        print(f"JSON:      {args.json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
