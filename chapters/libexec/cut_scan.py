#!/usr/bin/env python3
"""Locate scene cuts in a video, near a given time or across a list of times.

Shared by the chapter alignment and retiming tools so that "where is the cut?"
means exactly one thing wherever it is asked.

Three details make the difference between a useful answer and a misleading
one, and all were learned the hard way:

Where the seek landed. An input seek is a request, not a position: on an MPEG
program stream ffmpeg can land a few frames late (or, on some muxes, a minute
late), and there is nothing in a rebased timestamp to say so. A cut time built
as "requested start + rebased pts" is then late by exactly the landing error.
Timestamps are therefore read with -copyts, so every frame reports its own PTS,
and converted to player time by subtracting the container's start time -- the
origin mpv's time-pos and chapter marks count from. The lead-in below covers a
late landing; a landing beyond it is retried with a longer one, never guessed.

Seek artefact. The first frame decoded after a seek has no predecessor for the
scene filter to compare against, so it can read as a cut. Every frame's score
is read and the detections within a few frames of the first decoded frame are
discarded -- only those, not the whole lead-in, which would silently swallow a
genuine cut in the first fraction of a second when the read could not start
any earlier.

Interlaced pairs. Interlaced DV trips the detector on two adjacent frames for
one cut. Adjacent detections are collapsed to the earliest, which is the first
frame of the new scene -- adjacent only: two cuts a few frames apart, such as
a flash frame or an inserted frame between scenes, are two cuts, and a wider
collapse would hide the second behind the first.
"""
from __future__ import annotations

import argparse
from fractions import Fraction
import os
import re
import shutil
import subprocess
import sys

__version__ = "1.0.0"

PTS = re.compile(r"\bpts:(-?[0-9]+)")
FRAME_BLOCK = re.compile(r"^frame:.*?(?=^frame:|\Z)", re.MULTILINE | re.DOTALL)
WINDOW = re.compile(r"^lavfi\.audit_window=([0-9]+)$", re.MULTILINE)
SCORE = re.compile(r"^lavfi\.scene_score=([0-9.]+)$", re.MULTILINE)


class CutScanError(RuntimeError):
    """A scan could not be performed. Distinct from a scan that found nothing."""

# Declared so a host missing either gets an actionable message rather than a
# traceback, and so the contract suite can see the guard.
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")

# Default scene-change sensitivity. 0.05 finds hard cuts in analogue home
# video without drowning the result in camera motion; lower it to investigate a
# mark that looks unexplained, not to raise the pass rate of an audit.
DEFAULT_THRESHOLD = 0.05
DEFAULT_SPAN = 3.0
DEFAULT_LEAD = 0.5


def require(command):
    if shutil.which(command) is None:
        sys.exit(f"[ERROR] {command} not found (sudo apt install ffmpeg)")


def require_all():
    for command in REQUIRED_TOOLS:
        require(command)


def frame_rate(media):
    """(numerator, denominator) of the video stream's frame rate."""
    require("ffprobe")
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=r_frame_rate", "-of", "default=nw=1:nk=1", media],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
    if "/" in out:
        num, den = out.split("/")
        if int(den):
            return int(num), int(den)
    sys.exit(f"[ERROR] could not read a frame rate from {media}")


def duration(media):
    require("ffprobe")
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "csv=p=0", media],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
    try:
        return float(out)
    except ValueError:
        sys.exit(f"[ERROR] could not read a duration from {media}")


def _probe(media, *entries):
    require("ffprobe")
    return subprocess.run(
        ["ffprobe", "-v", "error", *entries, "-of", "default=nw=1:nk=1", media],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()


def time_base(media):
    """The video stream's time base as a Fraction: what a frame's pts counts in."""
    out = _probe(media, "-select_streams", "v:0", "-show_entries", "stream=time_base")
    try:
        return Fraction(out)
    except (ValueError, ZeroDivisionError):
        sys.exit(f"[ERROR] could not read a video time base from {media}")


def container_start(media):
    """Where player time starts: the container's start time in seconds.

    mpv's time-pos, and so every chapter mark, counts from here rather than
    from the first picture. On a DVD program stream the audio starts a few
    hundred milliseconds before the first frame, so the two differ; on DV they
    coincide at zero. A container that reports no start time starts at zero.
    """
    out = _probe(media, "-show_entries", "format=start_time")
    try:
        return float(out)
    except ValueError:
        return 0.0


def frame_origin(media):
    """Player time of the first decoded picture: where the frame grid begins.

    Frames sit at origin + n / fps, and a mark that names a frame sits on
    that grid. For DV the origin is zero; for a DVD program stream it is the
    audio lead-in, a fraction of a frame that no whole-frame arithmetic from
    zero can reproduce.
    """
    require("ffmpeg")
    proc = subprocess.run(
        ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error", "-copyts",
         "-i", media, "-an", "-frames:v", "1",
         # The print filter reports only frames carrying metadata, which a DV
         # frame does not; the scene score gives every frame an entry.
         "-vf", "select='gte(scene,0)',metadata=print:file=-", "-f", "null", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    match = PTS.search(proc.stdout)
    if proc.returncode != 0 or not match:
        detail = (proc.stderr or "").strip().splitlines()
        raise CutScanError(f"ffmpeg could not decode the first frame of {media}: "
                           f"{detail[-1] if detail else 'no message'}")
    return float(int(match.group(1)) * time_base(media)) - container_start(media)


def _scores_in_windows(media, windows, lead):
    """Every decoded frame's (player time, scene score) for each window.

    One ffmpeg process input-seeks each window `lead` seconds early. -copyts
    keeps each frame's own PTS, so where the seek actually landed does not
    matter to the times reported; it matters only to coverage, which the
    caller checks against the first frame decoded.
    """
    require("ffmpeg")
    base = float(time_base(media))
    origin = container_start(media)
    command = ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error", "-copyts"]
    for start, end in windows:
        scan_start = max(0.0, start - lead)
        command.extend(["-ss", f"{scan_start:.6f}", "-t", f"{end - scan_start:.6f}",
                        "-i", media])
    filters = []
    for index in range(len(windows)):
        filters.append(
            f"[{index}:v]select='gte(scene,0)',"
            f"metadata=mode=add:key=lavfi.audit_window:value={index},"
            "metadata=print:file=-"
            f"[audit{index}]")
    command.extend(["-filter_complex_threads", "1",
                    "-filter_complex", ";".join(filters)])
    for index in range(len(windows)):
        command.extend(["-map", f"[audit{index}]"])
    command.extend(["-an", "-f", "null", "-"])
    proc = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True)
    # A failed decode must never be reported as "no cut here". The callers
    # treat an empty result as continuous footage, which is a legitimate and
    # common finding -- so a silent failure would turn a broken read into a
    # clean audit. Raise instead, with what ffmpeg said.
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip().splitlines()
        raise CutScanError(
            f"ffmpeg failed on {media} while scanning {len(windows)} range(s) "
            f"(exit {proc.returncode}): {detail[-1] if detail else 'no message'}")
    scores = [[] for _ in windows]
    for block in FRAME_BLOCK.findall(proc.stdout):
        pts = PTS.search(block)
        window = WINDOW.search(block)
        score = SCORE.search(block)
        if not pts or not window or not score:
            continue
        index = int(window.group(1))
        if index >= len(windows):
            continue
        scores[index].append((int(pts.group(1)) * base - origin, float(score.group(1))))
    for frames in scores:
        frames.sort()
    return scores


def _cuts_from_scores(frames, start, end, threshold, fps):
    """Cuts within [start, end] from one window's decoded frames."""
    if not frames:
        return []
    first = frames[0][0]
    artefact = 3 / fps
    hits = [t for t, score in frames if score > threshold and t - first > artefact]
    kept = []
    for hit in hits:
        if not kept or hit - kept[-1] > 1.5 / fps:   # adjacent: same cut, second field
            kept.append(hit)
    # Collapsed before trimming, so a cut whose first frame falls just inside
    # the lead-in is not reported by its second.
    return [hit for hit in kept if start <= hit <= end]


def cuts_in_ranges(media, ranges, threshold=DEFAULT_THRESHOLD,
                   lead=DEFAULT_LEAD, fps=None):
    """Scene cuts in several player-relative ranges, earliest first.

    Overlapping ranges are merged, and the remaining windows are decoded by
    one ffmpeg process. A window whose first decoded frame comes after the
    window's start was not covered -- the seek landed beyond the lead-in --
    and is read again with a longer lead-in rather than reported as quiet.
    Returns the cuts and the number of windows decoded.
    """
    fps = fps or (lambda n, d: n / d)(*frame_rate(media))
    merged = []
    for start, end in sorted((max(0.0, float(a)), float(b)) for a, b in ranges
                             if float(b) > max(0.0, float(a))):
        if merged and start <= merged[-1][1] + lead:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    if not merged:
        return [], 0

    cuts = []
    pending = list(merged)
    this_lead = lead
    while pending:
        scores = _scores_in_windows(media, pending, this_lead)
        short = []
        for (start, end), frames in zip(pending, scores):
            covered = frames and (frames[0][0] <= start + 0.5 / fps or start - this_lead <= 0)
            if covered:
                cuts.extend(_cuts_from_scores(frames, start, end, threshold, fps))
            else:
                short.append((start, end))
        pending = short
        if pending:
            this_lead *= 4
            if this_lead > 128 * lead:
                raise CutScanError(
                    f"seeking {media} landed more than {this_lead / 4:.0f}s late at "
                    + ", ".join(f"{start:.3f}s" for start, _ in pending))
    return sorted(cuts), len(merged)


def cuts_near(media, centre, span=DEFAULT_SPAN, threshold=DEFAULT_THRESHOLD,
              lead=DEFAULT_LEAD, fps=None):
    """Scene cuts within `span` seconds of `centre`, earliest first."""
    cuts, _ = cuts_in_ranges(media, [(centre - span, centre + span)],
                             threshold=threshold, lead=lead, fps=fps)
    return [c for c in cuts if abs(c - centre) <= span]


def nearest_cut(media, centre, **kwargs):
    """The single cut closest to `centre`, or None when the region is quiet."""
    found = cuts_near(media, centre, **kwargs)
    return min(found, key=lambda c: abs(c - centre)) if found else None


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(__file__),
        description="List scene cuts near a time in a video.",
        epilog="Times are seconds. Offsets are reported relative to TIME, in "
               "seconds and in frames.")
    parser.add_argument("media", help="video file to scan")
    # An option, not a positional: a bare number beside a path is easy to
    # transpose, and either order is accepted by the shell without complaint.
    parser.add_argument("--time", type=float, required=True, metavar="SECONDS",
                        help="centre of the search, in seconds")
    parser.add_argument("--span", type=float, default=DEFAULT_SPAN, metavar="SECONDS",
                        help=f"search this far either side (default: {DEFAULT_SPAN})")
    parser.add_argument("--threshold", type=float, default=DEFAULT_THRESHOLD,
                        metavar="SCORE",
                        help="scene-change sensitivity, 0-1 "
                             f"(default: {DEFAULT_THRESHOLD}; lower finds more)")
    parser.add_argument("--lead", type=float, default=DEFAULT_LEAD, metavar="SECONDS",
                        help="decoded but discarded before the search region, so the "
                             f"post-seek frame is not read as a cut (default: {DEFAULT_LEAD})")
    parser.add_argument("-V", "--version", action="version",
                        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if not os.path.isfile(args.media):
        sys.exit(f"[ERROR] media not found: {args.media}")
    num, den = frame_rate(args.media)
    fps = num / den
    found = cuts_near(args.media, args.time, span=args.span,
                      threshold=args.threshold, lead=args.lead, fps=fps)
    if not found:
        print(f"[INFO] no cut within {args.span}s of {args.time:.3f}s "
              f"at threshold {args.threshold}")
        return 0
    print(f"{'cut (s)':>12}  {'offset (s)':>11}  {'offset (frames)':>15}")
    for cut in found:
        print(f"{cut:12.3f}  {cut - args.time:+11.3f}  {(cut - args.time) * fps:+15.1f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
