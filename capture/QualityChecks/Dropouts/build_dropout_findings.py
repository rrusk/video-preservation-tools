#!/usr/bin/env python3
"""Build or update a tape's folder of dropout findings.

A findings tree has one folder per tape and nothing else to learn:

    <root>/                                     default $VIDEO_PRESERVATION_ROOT/dropout_detections
      <tape>/
        findings.tsv        every event: DV time, type, verdict, action, source, stills;
                            most severe first, a review column to fill in
        <tape>_<HH-MM-SS.mmm>_<kind>.png        the frames: the DV row, over the DVD row when there is one
        <tape>_<HH-MM-SS.mmm>_<kind>_rows.png   the damaged rows magnified (field, line)
        <tape>_<HH-MM-SS.mmm>_missed.png        a moment marked by hand with nothing detected near it
        recapture/                              the tape's RECAPTURE stills linked together
        events.json, verdicts.json, classify.log
      REVIEW_PLAN.md, RECAPTURE_PLAN.md         what to decide, tape by tape / the recaptures
      _inputs/<tape>.scan.json                  the full-tape scan, kept for re-runs
      alignment/<pair>.alignment.json           a DVD pair's working alignment, changed only by blinks
                <pair>.review/                  the points the DVD comparison proposes, with their stills
                <pair>.declined.json            points a blink replaced, kept as the record
      blinks/                                   blink_align.py's blinks and saves

File names carry the tape and the DV time, so a folder listing is the tape's
timeline and files from every run and source sort together. Each run of this
tool rebuilds the tape's folder from all of its sources, so the folder is
always one consistent snapshot rather than an accumulation.

A capture on its own is enough: every event is listed with its stills,
most severe first, verdict "not compared". Whether a defect is on the tape or
that playback's cannot be told from one capture, so a recapture is offered
with its outcome unknown, and the in-place repair named for when it does not
help. A tape that also has a DVD transfer (--alignment, the pair's
alignment.json) is judged against it as well (judge_dropouts.py): on the
tape, the playback's alone, or the footage itself.

With --donor (another capture of the same tape, repeatable) every event not
shown to be on the tape is looked for in the donor by picture and the donor
scanned there; one the donor is clean at becomes a SPLICE, with the
dv_replace_frames.sh command (donor time, offset, frame range) in
findings.tsv and a still of the event beside the donor's frames.

Sources, any combination:
    --scan             a full-tape scan (detect_dropouts.py --lines), kept
                       under _inputs/ and reused unless --rescan
    --events FILE      an events JSON from detect_dropouts.py, tagged with the
                       file's "note" (a scan around a hand-written note, the
                       events of an old view script); one whose "scope" is
                       "full" counts as a full-tape scan
    --marks TSV        a glitches.tsv of hand-recorded moments: each gets a
                       30 s scan around it, and one with nothing detected
                       on the marked frame gets a MISSED still and a findings
                       row; --marks-capture names the capture the marks
                       were made on when it is not the tape's DV (a later
                       trim or reconvert), and each mark is then located on
                       the tape by picture

With a DVD, the comparison measures where the two transfers line up at
recording breaks and at defects both carry, and proposes those as alignment
points. A proposal is a place to blink, never an offset to take: it waits in
alignment/<pair>.review/ until blink_align.py --proposals blinks it, and only
a blink's save changes the pair's working alignment, which the next build
judges against and --copy-alignments later copies to the alignment kept
beside the DVD. Nothing else here writes to the archive.

Usage:
    build_dropout_findings.py --dv capture.dv [--alignment pair/alignment.json] \\
        [--scan] [--events FILE ...] [--marks glitches.tsv [--marks-capture other.dv]] [--root TREE]
    build_dropout_findings.py --write-plans     REVIEW_PLAN.md and RECAPTURE_PLAN.md from every tape's findings
"""
from __future__ import annotations

import argparse
import contextlib
import csv
from datetime import datetime, timezone
import errno
import functools
import glob
import hashlib
import itertools
import json
import math
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
from typing import NamedTuple
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import judge_dropouts as cls              # noqa: E402
import detect_dropouts as dd                # noqa: E402
from frame_access import ReadFailed         # noqa: E402

__version__ = "1.0.0"
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
TOOL = os.path.relpath(os.path.join(HERE, "build_dropout_findings.py"), REPO)
BLINK = os.path.relpath(os.path.join(HERE, "blink_align.py"), REPO)
GUI = os.path.relpath(os.path.join(HERE, "decide_dropouts_gui.py"), REPO)
PREVIEW = os.path.relpath(os.path.join(HERE, "preview_repairs.py"), REPO)
EXAMPLE = "examples/build_hi8_dropout_findings.sh"
README = os.path.join(HERE, "README.md")
DEFAULT_ROOT = os.path.join(os.environ.get("VIDEO_PRESERVATION_ROOT") or os.path.expanduser("~/VideoPreservation"),
                            "dropout_detections")
ALIGNMENT_DIR = "alignment"      # a DVD pair's working alignment, its proposals and declines
BLINKS_DIR = "blinks"            # blink_align.py's walks and runs


def run_in_repo(*commands: str) -> list[str]:
    """A plan's shell block: the commands name the repo's scripts by their
    paths in it, so the block starts by changing to the repo."""
    return ["```bash", f"cd {shlex.quote(REPO)}", *commands, "```"]
MARK_WINDOW = 15.0          # seconds scanned either side of a hand-recorded mark
MARK_FRAMES = 1             # a detected event on the marked frame, or this many frames from it, answers a mark
MARK_UNLOCATED = "not found here by picture"    # said of a mark on another capture this one does not show
LOCATE_WINDOW = 15.0        # seconds searched either side when a mark is on another capture
LOCATE_MATCH = 0.97         # thumbnail correlation that identifies the same picture
DONOR_WINDOW = 60.0         # seconds searched either side for an event's moment in another capture
LOCATE_RUN = 2.0            # seconds of pictures matched as a run to find a moment in another capture
DONOR_SCAN = 2.0            # seconds scanned either side of that moment in the donor
DONOR_TOLERANCE = 0.5       # a donor event this close to the moment means the donor is damaged too
DVD_NEAR = 3.0              # a DVD event this close to a missed mark's mapped moment is reported with it


def hms(t: float) -> str:
    return cls.hms(t)


def tape_of(dv: str) -> str:
    return os.path.splitext(os.path.basename(dv))[0]


# The row-band pass, on in every scan: a band of lines turned to noise in a
# dim scene changes too little for its floor of 30 levels, so it is lowered,
# and the ratios raised to keep motion out (a lecture's damaged band: 3.2x the
# rest of the picture, 5x its own history).
ROW_BAND_ARGS = ["--rows", "20", "--row-floor", "15", "--row-ratio", "3.0", "--row-jump", "4.5"]


def run_detector(dv: str, out: str, start: float | None = None, duration: float | None = None) -> list[dict]:
    """detect_dropouts.py --lines and the row-band pass over the whole tape
    or a window; the events, with the JSON left at `out`."""
    cmd = ["python3", os.path.join(HERE, "detect_dropouts.py"), dv, "--lines", *ROW_BAND_ARGS, "--no-view-script",
           "--events-json", out]
    if start is not None:
        cmd += ["-s", f"{max(0.0, start):.3f}", "-d", f"{duration:.3f}"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or not os.path.exists(out):
        raise SystemExit(f"[ERROR] detector failed on {dv}: {r.stderr.strip()[-400:]}")
    with open(out, encoding="utf-8") as fh:
        return json.load(fh).get("events", [])


def run_showing_progress(cmd: list[str]) -> tuple[int, str, str]:
    """Run a long step -- a full scan, the judging -- showing its stderr as it
    comes, indented under the step: the progress lines and any warnings. Its
    stdout and stderr are still returned whole, for the step's log and for the
    error message if it fails."""
    with tempfile.TemporaryFile("w+", encoding="utf-8") as out:
        proc = subprocess.Popen(cmd, stdout=out, stderr=subprocess.PIPE, text=True)
        err = []
        for line in proc.stderr:
            err.append(line)
            print("    " + line.rstrip("\n"), flush=True)
        proc.wait()
        out.seek(0)
        return proc.returncode, out.read(), "".join(err)


def locate(src: str, t: float, dst: str, fps: float, window: float = LOCATE_WINDOW) -> float | None:
    """DV time on `dst` of the picture `src` shows at `t`, by thumbnail
    correlation over +-window, or None."""
    import numpy as np
    f = round(t * fps)
    ref = cls.dv_thumbnails(src, f, 1)
    if len(ref) != 1 or ref[0].std() < cls.BREAK_FLAT:
        return None
    first = max(0, f - round(window * fps))
    cand = cls.dv_thumbnails(dst, first, round(2 * window * fps))
    if not len(cand):
        return None
    cr = cls.corr_rows(cand, ref[0])
    best = int(np.argmax(cr))
    return (first + best) / fps if cr[best] >= LOCATE_MATCH else None


def repaint_banners(out_dir: str, row: dict, r: dict, banner: str, note: str) -> None:
    """Repaint the banner of each of a finding's stills (`row`, and its
    verdict `r`) for the action it now has. A still whose banner cannot be
    repainted would show the old action, so it is removed and no longer
    listed; the next build draws it again (the judge finds it missing and
    does not reuse it)."""
    gone = set()
    for p in (x for x in row["stills"].split(";") if x):
        try:
            cls.rebanner(os.path.join(out_dir, p), banner, note)
        except ReadFailed as exc:
            if os.path.exists(os.path.join(out_dir, p)):
                os.remove(os.path.join(out_dir, p))
            gone.add(os.path.basename(p))
            print(f"  [WARN] {p}: banner not repainted, still removed: {exc}", file=sys.stderr)
    if gone:
        row["stills"] = ";".join(p for p in row["stills"].split(";") if p and os.path.basename(p) not in gone)
        r["stills"] = [p for p in r.get("stills", []) if os.path.basename(p) not in gone]


def finding_secs(r: dict, fps: float) -> float:
    """The DV moment a blink of finding `r` is centred on: the frame its
    stills show large beside the DVD (shown_frame), so the blink's centre
    pair is the frame that was judged; the event's first frame where that
    frame is not recorded."""
    try:
        return int(r["shown_frame"]) / fps
    except (KeyError, TypeError, ValueError):
        return dd.parse_seek_seconds(r["dv_time"])


def add_shown_frames(root: str) -> tuple[int, list[str], list[str]]:
    """Fill in the shown_frame column -- the frame each finding's still
    shows large, which its blinks are centred on -- for findings built
    before the judge recorded it, from each tape's verdicts.json, without
    judging again: the same choice the still was drawn with (break anchors
    and the frame that kept the event included). Every finding but a hand
    mark (type mark) must be found: by its verdict's index, at the same DV
    time. Returns (how many were filled; what could not be -- a tape with
    no readable verdicts or capture, a finding with no verdict or whose
    frames cannot be read, each left blank; the donor stills drawn before
    the donor still showed the same frame, which show another and are
    redrawn by the tape's next build)."""
    filled, failed, stale = 0, [], []
    for path in sorted(glob.glob(os.path.join(root, "*", "findings.tsv"))):
        folder = os.path.dirname(path)
        tape = os.path.basename(folder)
        head, rows = read_findings(path)
        todo = [row for row in rows if not row.get("shown_frame") and row.get("type") != "mark"]
        if not todo:
            continue
        try:
            with open(os.path.join(folder, "verdicts.json"), encoding="utf-8") as fh:
                verdicts = json.load(fh)
        except (OSError, ValueError) as exc:
            failed.append(f"{tape}: verdicts.json not readable ({exc}); {len(todo)} finding(s) left blank")
            continue
        dv = verdicts.get("dv")
        if not dv or not os.path.isfile(dv):
            failed.append(f"{tape}: capture {dv} not found; {len(todo)} finding(s) left blank")
            continue
        fps = float(verdicts.get("dv_fps") or dd.probe_fps(dv))
        by_index = {str(r.get("index")): r for r in verdicts.get("results") or []}
        changed = False
        for row in todo:
            r = by_index.get(row.get("index"))
            if r is None or hms(float(r["dv_secs"])) != row.get("dv_time"):
                failed.append(f"{tape} {row.get('dv_time')} (#{row.get('index')}): no verdict at that time")
                continue
            first, n = round(float(r["dv_secs"]) * fps), int(r.get("frame_count") or 1)
            f = cls.shown_frame_or_none(dv, float(r["dv_secs"]), fps, n, r.get("break"),
                                        (r.get("scene_kept") or {}).get("frame"))
            if f is None:
                failed.append(f"{tape} {row['dv_time']}: frames could not be read")
                continue
            row["shown_frame"] = str(f)
            changed = True
            filled += 1
            # A donor still was drawn with its own choice of frame: the
            # event's frames alone, without the anchors or the frame that
            # kept the event.
            if row.get("donor_file") and any("_donor" in x for x in (row.get("stills") or "").split(";")):
                try:
                    own = cls.shown_frame(dv, first, n, fps)
                except cls.ReadFailed:
                    own = None
                if own != f:
                    stale.append(f"{tape} {row['dv_time']} (#{row['index']}): the donor still shows frame "
                                 f"{own}, the finding's still frame {f}")
        if changed:
            write_findings(path, head, rows)
    return filled, failed, stale


def damaged_rows(row: dict, r: dict) -> tuple[int, int] | None:
    """The damaged rows of a finding (`row`, from findings.tsv), for the
    marks at a still's margins and its magnified-rows still: the finding's
    own "rows" -- which the judge fills for every kind, a band's worked out
    from its band -- else the verdict's (`r`), which holds them for line
    events only; None for a whole-frame event."""
    text = (row.get("rows") or "").strip()
    if "-" in text:
        a, b = text.split("-", 1)
        try:
            return int(a), int(b)
        except ValueError:
            pass
    return tuple(r["rows"]) if r.get("rows") else None


def dvd_only_note(note: str) -> bool:
    """Whether a mark's note records a glitch on the DVD that the DV does
    not have ("Glitch on DVD, none on DV", "DVD glitch"): the DVD named as
    having it, the DV not -- a DVD named only as lacking it ("not seen on
    DVD") or with "also" (both have it) is not such a note, nor is one
    that says the DV has it. Nothing detected on the DV at such a mark is
    what the note says, not a miss."""
    n = " ".join(note.lower().split())
    if re.search(r"\balso\b|\bboth\b", n):
        return False
    # A DVD named as lacking the glitch does not count as naming it.
    has = re.sub(r"\b(not|none|nothing)\s+(seen\s+)?((on|in)\s+)?(the\s+)?(\d{4}\s+)?dvd\b", "", n)
    if not re.search(r"\bdvd\b", has):
        return False
    # The DV named only as lacking it, or as the clock a time is given on.
    rest = re.sub(r"\b(none|not|nothing)\s+(seen\s+)?((on|in)\s+)?(the\s+)?dv\b|\bdv\s+time\b", "", n)
    return not re.search(r"\bdv\b", rest)


def covers_mark(e: dict, t: float, fps: float) -> bool:
    """Whether detected event `e` is the finding of a mark at DV time `t`:
    its frames include the marked frame, give or take MARK_FRAMES for the
    player's rounding. An event a few frames away is a different frame --
    the second of two glitches you marked, the start or end of one -- and
    leaves the mark a finding of its own."""
    f = round(t * fps)
    first = int(e["start_frame"]) if e.get("start_frame") is not None else round(float(e["start_secs"]) * fps)
    last = first + int(e.get("frame_count") or 1) - 1
    return first - MARK_FRAMES <= f <= last + MARK_FRAMES


def locate_run(src: str, t: float, dst: str, fps: float, window: float,
               span: float = LOCATE_RUN, every: int = 6, shift: int = 0) -> tuple[float, float] | None:
    """DV time on `dst` of the moment `src` shows at `t`, by matching a run
    of thumbnails over the `span` seconds before t (one every `every`
    frames) jointly against `dst` over +-window around t, moved by `shift`
    frames (where `dst` starts later on the tape than `src`, a negative
    shift): the small movements in a shot that a single frame cannot tell
    apart resolve to one offset. Returns (time on dst, mean correlation) or
    None."""
    import numpy as np
    f = round(t * fps)
    k = round(span * fps)
    ref = cls.dv_thumbnails(src, f - k, k + 1)          # frames f-k .. f
    if len(ref) != k + 1:
        return None
    first = max(0, f + shift - k - round(window * fps))
    cand = cls.dv_thumbnails(dst, first, k + 1 + round(2 * window * fps))
    if len(cand) < k + 1:
        return None
    picks = [i for i in range(0, k + 1, every) if ref[i].std() >= cls.BREAK_FLAT]
    if len(picks) < 3:
        return None
    cr = np.zeros(len(cand) - k)
    for i in picks:
        cr += cls.corr_rows(cand[i:i + len(cr)], ref[i])
    cr /= len(picks)
    best = int(np.argmax(cr))
    if cr[best] < LOCATE_MATCH - 0.05:
        return None
    return (first + best + k) / fps, float(cr[best])


def place_in_donor(dv: str, f_ref: int, donor: str, t_guess: float, fps: float) -> int | None:
    """The donor's frame showing DV frame `f_ref`, searched within
    PLACE_SEARCH frames of `t_guess` by the finer thumbnail that tells
    consecutive frames of a pan apart (the nearest of near-ties, as the
    stills place their rows). None when nothing there matches or the
    frame is flat."""
    ref = cls.dv_thumbnails(dv, f_ref, 1, cls.PLACE_THUMB)
    first = max(0, round(t_guess * fps) - cls.PLACE_SEARCH)
    cand = cls.dv_thumbnails(donor, first, 2 * cls.PLACE_SEARCH + 1, cls.PLACE_THUMB)
    if len(ref) != 1 or ref[0].std() < cls.BREAK_FLAT or not len(cand):
        return None
    cr = cls.corr_rows(cand, ref[0])
    centre = round(t_guess * fps) - first
    best = max(range(len(cr)), key=lambda i: (cr[i] >= cr.max() - 0.0005, -abs(i - centre)))
    return first + best if cr[best] >= cls.BREAK_MATCH else None


def on_event_frames(first: int, last: int, fd: int, n: int) -> bool:
    """Whether a donor event running frames [first, last] falls on the
    event's own frames in the donor, [fd, fd + n - 1].

    A frame either side is not the same frame. At thirty frames a second a
    defect on the next frame is a different defect, and the conclusion this
    decides -- both playbacks damaged here, so the tape carries it and no
    recapture will help -- is the one conclusion in the review that cannot
    be undone by looking again."""
    return first <= fd + n - 1 and last >= fd


@functools.lru_cache(maxsize=None)
def frame_bytes(path: str) -> int:
    """A raw DV file's frame size, probed once per file."""
    return cls.dv_bytes(path)


def video_blocks(path: str, frame: int) -> bytes | None:
    """The video DIF blocks of one raw DV frame -- its picture, without the
    header, subcode, VAUX and audio blocks a video-only repair keeps from the
    frame it fills. None past the end of the file."""
    size = frame_bytes(path)
    if frame < 0:
        return None
    try:
        with open(path, "rb") as fh:
            fh.seek(frame * size)
            data = fh.read(size)
    except OSError:
        return None
    if len(data) != size:
        return None
    return b"".join(data[i:i + 80] for i in range(0, size, 80) if data[i] >> 5 == 4)


def copied_frames(dv: str, f0: int, donor: str, fd: int, n: int) -> bool:
    """Whether any of an event's frames [f0, f0 + n - 1] is, bit for bit, the
    same picture as the donor's frame placed on it: a frame copied from one
    file into the other, as a repair copies one. Two playbacks never decode
    the same noise, so a copied frame is one playback seen twice -- no
    second opinion on the tape, and no clean source to splice from."""
    for k in range(n):
        ours = video_blocks(dv, f0 + k)
        if ours is not None and ours == video_blocks(donor, fd + k):
            return True
    return False


class DonorStart(argparse.Action):
    """--donor-start SECONDS, for the --donor given just before it."""

    def __call__(self, parser, namespace, value, option_string=None):
        if not namespace.donor:
            parser.error("--donor-start follows the --donor it gives the start of")
        if not math.isfinite(value):
            parser.error(f"--donor-start: not a finite number of seconds: {value}")
        starts = dict(namespace.donor_start or {})
        starts[namespace.donor[-1]] = value
        namespace.donor_start = starts


def donor_absence(donors: list[str], why: dict[str, str]) -> str:
    """Why no donor said anything about a moment: the reason each donor
    passed over was given (donor_check's notes), the rest not found."""
    lost = [tape_of(x) for x in donors if x not in why]
    return "; ".join([why[x] for x in donors if x in why]
                     + (["moment not found in " + ", ".join(lost)] if lost else []))


def donor_rank(found: dict) -> int:
    """How far a donor's answer can be taken, lowest first.

    0  pinned and clean on the event's frames -- a splice to try, and
       nothing a further donor could better, so the search stops here
    1  pinned and damaged on those same frames -- two playbacks agree and
       the tape is treated as carrying it, but a donor clean here would
       still be worth more, so the search goes on
    2  unpinned and something found about here -- which frames were
       examined is not certain, so it settles nothing; reported ahead of 3
       because a warning is worth more to the reviewer than a reassurance
       that rests on the same uncertain placement
    3  unpinned and nothing found about here

    Whether a hit falls on the event's own frames is what separates 0 from
    1, and it can only separate them where the frames are pinned: unpinned,
    the frames are good to a few either way, so a hit that misses them by
    one is not meaningfully different from a hit that lands on them. The
    unpinned ranks therefore turn on whether anything was found at all."""
    if found["pinned"]:
        return 0 if not found["same_frame"] else 1
    return 2 if not found["clean"] else 3


def pick_donor(results) -> dict | None:
    """The answer to report from several donors: the one that can be taken
    furthest (donor_rank), the earliest given where two rank alike.
    `results` is consumed lazily and abandoned as soon as an answer nothing
    could better is found, so a later donor is scanned only while it might
    still improve on what is in hand."""
    best = None
    for found in results:
        if best is None or donor_rank(found) < donor_rank(best):
            best = found
        if donor_rank(best) == 0:
            break
    return best


def donor_check(dv: str, donors: list[str], r: dict, fps: float, inputs: str,
                starts: dict[str, float] | None = None, notes: dict[str, str] | None = None) -> dict | None:
    """Is another capture of the same tape clean where this DV-only event
    is? The moment is found in each donor by a run of pictures (the
    LOCATE_RUN seconds before the event, or after it where those cannot be
    matched -- the start of a tape, flat frames after a break), then the
    event's own frames are pinned by placing the good frame before (or
    after) the event; the donor is scanned around it, and its events are
    sorted into those overlapping the event's own frames [fd, fd + n - 1]
    (both playbacks damaged on the same frames: the tape's) and those
    merely near them (within DONOR_TOLERANCE, the donor clean on the
    frames themselves). A frame either side is near, not same: at 30
    frames a second a defect on the next frame is a different defect. The first
    donor clean on the frames is the one to splice from -- a candidate,
    since "clean" here means only that this detector finds nothing there;
    the donor's frames are checked by eye in the still and in
    dv_replace_frames.sh's alignment. Every donor given is examined until one
    is pinned and clean on the frames (pick_donor), so an uncertain answer
    from the first never hides a certain one from the next. `r` is the
    classifier's result record, which carries the event's own frames.
    Returns the donor, its
    time, the offset (original ahead of donor, dv_replace_frames.sh's
    convention), whether the frames were pinned, `same_frame`, `clean`
    (nothing within DONOR_TOLERANCE at all) and the donor's events, or
    None when no donor holds the moment. `pinned` decides what may be
    concluded: without it the donor's frames were placed by the run of
    pictures before the event and are good to a few frames, which is not
    close enough to call a defect there the same defect.

    `starts` gives where on this capture's timeline a donor's first frame
    falls, for a donor that is not a capture of the whole tape from its
    start (a fragment captured later, from the middle); 0 for the rest. A
    donor whose span does not hold the event is not searched. A donor whose
    pinned frames are the event's own frames copied (copied_frames) is
    passed over: it is no second playback there. Why each donor passed over
    was, is put in `notes`, by donor."""
    f0 = int(r["start_frame"])
    n = int(r["frame_count"])
    t_before = max(0.0, (f0 - 1) / fps)

    run = round(LOCATE_RUN * fps)

    def examined():
        for donor in donors:
            d = round((starts or {}).get(donor, 0.0) * fps)   # this capture's frame at the donor's frame 0
            try:
                frames = os.path.getsize(donor) // frame_bytes(donor)
            except OSError:
                frames = None                          # unread here; the search below reads it or finds nothing
            if frames is not None and not (0 <= f0 - d and f0 - d + n <= frames):
                if notes is not None:
                    notes[donor] = (f"outside {tape_of(donor)}, which holds "
                                    f"{hms(max(0, d) / fps)}-{hms((d + frames) / fps)} of this capture")
                continue
            # A run of pictures, or a frame to pin by, is looked for only
            # where the donor holds it: past either end of the donor the
            # search finds whatever its first or last frames look like.
            def holds(first, last):
                return first >= 0 and (frames is None or last < frames)
            loc = None
            if holds(f0 - 1 - run - d, f0 - 1 - d):
                loc = locate_run(dv, t_before, donor, fps, DONOR_WINDOW, shift=-d)
            if loc is not None:
                fd = round(loc[0] * fps) + 1           # the event's first frame in the donor, to a few frames
            else:
                # No run of pictures before the event to match -- the start
                # of the tape or of the donor, or flat frames after a break:
                # the run after it.
                if holds(f0 + n - d, f0 + n + run - d):
                    loc = locate_run(dv, (f0 + n + run) / fps, donor, fps, DONOR_WINDOW, shift=-d)
                if loc is None:
                    continue
                fd = round(loc[0] * fps) - n - run
            placed = None
            if holds(f0 - 1 - d, f0 - 1 - d):
                placed = place_in_donor(dv, f0 - 1, donor, (fd - 1) / fps, fps)
            if placed is not None:
                fd = placed + 1
            elif holds(f0 + n - d, f0 + n - d):
                placed = place_in_donor(dv, f0 + n, donor, (fd + n) / fps, fps)
                if placed is not None:
                    fd = placed - n
            if placed is not None and copied_frames(dv, f0, donor, fd, n):
                if notes is not None:
                    notes[donor] = (f"{tape_of(donor)} holds these very frames, copied from one file into the "
                                    f"other: one playback seen twice, no evidence either way")
                continue
            t_donor = fd / fps
            tag = cls.hms(t_donor).replace(":", "-")
            out = os.path.join(inputs, f"{tape_of(donor)}.donor_{tag}.json")   # `inputs` is the staging scans folder
            hits = [e for e in run_detector(donor, out, t_donor - DONOR_SCAN, 2 * DONOR_SCAN)
                    if float(e["start_secs"]) - DONOR_TOLERANCE <= t_donor + n / fps
                    and float(e["end_secs"]) + DONOR_TOLERANCE >= t_donor]
            def frames_of(e):
                a = int(e.get("start_frame") or round(float(e["start_secs"]) * fps))
                return a, a + int(e.get("frame_count") or 1) - 1
            # The event occupies the donor's frames [fd, fd + n - 1]. Only a
            # donor event overlapping those frames is on the same frames; one
            # ending the frame before, or starting the frame after, is near
            # them, and the difference decides whether a recapture is dropped.
            same = [e for e in hits if on_event_frames(*frames_of(e), fd, n)]
            yield {"donor": donor, "donor_secs": t_donor, "offset": float(r["dv_secs"]) - t_donor,
                   "pinned": placed is not None, "clean": not hits, "same_frame": bool(same),
                   "donor_events": [(e["type"], cls.hms(float(e["start_secs"]))) for e in hits],
                   "same_events": [(e["type"], cls.hms(float(e["start_secs"]))) for e in same]}
    return pick_donor(examined())


def read_marks(tsv: str, capture: str) -> list[tuple[float, str]]:
    """(seconds, note) of the marks in a glitches.tsv made on `capture`."""
    marks = []
    with open(tsv, encoding="utf-8") as fh:
        for row in csv.DictReader(fh, delimiter="\t"):
            if os.path.basename(row.get("source_file", "")) != os.path.basename(capture):
                continue
            marks.append((float(row["position_seconds"]), row.get("note", "")))
    return marks


SAME_EVENT_FRAMES = 2       # two records of one event start within this many frames of each other


def same_event(a: dict, b: dict, fps: float = 30000 / 1001) -> bool:
    """Two records of one event -- the same detector reporting the same
    frames from two scans: the same kind; for a line event the same start
    within SAME_EVENT_FRAMES and overlapping rows, for a field event the
    same band, for a whole-frame event overlapping frame intervals. Two
    hairlines on the same rows half a second apart are two events."""
    if a["type"] != b["type"]:
        return False
    fa, fb = int(a.get("start_frame") or round(float(a["start_secs"]) * fps)), \
        int(b.get("start_frame") or round(float(b["start_secs"]) * fps))
    if a["type"] in ("line", "field"):
        if abs(fa - fb) > SAME_EVENT_FRAMES:
            return False
        ra, rb = a.get("rows"), b.get("rows")
        if ra and rb:
            return ra[0] <= rb[1] and rb[0] <= ra[1]
        return a.get("hot_band") == b.get("hot_band")
    ea, eb = fa + int(a.get("frame_count") or 1) - 1, fb + int(b.get("frame_count") or 1) - 1
    return fa <= eb + SAME_EVENT_FRAMES and fb <= ea + SAME_EVENT_FRAMES


def merge(events: list[dict]) -> list[dict]:
    """One record per event: the same event found by several sources keeps
    one copy naming them all, scans and scripts first, hand marks after."""
    events.sort(key=lambda e: (float(e["start_secs"]), e.get("source", "").startswith("glitches.tsv"),
                               e.get("source", "")))
    out: list[dict] = []
    for e in events:
        twin = next((o for o in out if same_event(o, e)), None)
        if twin is not None:
            have = twin.get("source", "")
            if e.get("source") and e["source"] not in have.split("; "):
                twin["source"] = f"{have}; {e['source']}" if have else e["source"]
            continue
        out.append(e)
    return out


def read_findings(path: str) -> tuple[list[str], list[dict]]:
    """(comment lines, rows) of a findings.tsv, or ([], []) when absent."""
    if not os.path.exists(path):
        return [], []
    with open(path, encoding="utf-8") as fh:
        lines = fh.readlines()
    head = [l for l in lines if l.startswith("#")]
    return head, list(csv.DictReader([l for l in lines if not l.startswith("#")], delimiter="\t"))


def write_findings(path: str, head: list[str], rows: list[dict]) -> None:
    cols: list[str] = []
    for r in rows:
        for c in r:
            if c not in cols:
                cols.append(c)
    # Written beside it and put in place whole: an interruption or a full
    # disk leaves the findings, and the reviews in them, as they were.
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.writelines(head)
        fh.write("\t".join(cols) + "\n")
        for r in rows:
            fh.write("\t".join(r.get(c, "") or "" for c in cols) + "\n")
    os.replace(tmp, path)


REVIEW_MATCH_FRAMES = 2     # a rebuilt event within this many frames of a reviewed one, same kind, keeps its review


def _row_identity(r: dict):
    """(type, start frame, rows or None) of a findings row, or None."""
    try:
        f = int(r.get("dv_frame") or "")
    except ValueError:
        return None
    rows = None
    if r.get("rows"):
        a, b = r["rows"].split("-")
        rows = (int(a), int(b))
    return r.get("type"), f, rows


def carry_reviews(old: list[dict], new: list[dict]) -> int:
    """Copy the review column from the previous findings onto the rebuilt
    ones by event identity -- the same kind within REVIEW_MATCH_FRAMES, and
    for a single-field event overlapping rows -- each old review used
    once, so a rebuild never erases a decision and never moves one onto a
    different defect in the same frame. Returns how many carried."""
    carried = 0
    unused = [(o, _row_identity(o)) for o in old if o.get("review")]
    # Exact frame matches are settled before near ones, so two reviewed
    # events a frame or two apart on the same rows cannot swap verdicts
    # when the queue's order changes.
    for tolerance in (0, REVIEW_MATCH_FRAMES):
        for r in new:
            if r.get("review"):
                continue
            ident = _row_identity(r)
            if ident is None:
                continue
            kind, f, rows = ident
            for k, (o, oi) in enumerate(unused):
                if oi is None or oi[0] != kind or abs(oi[1] - f) > tolerance:
                    continue
                if rows and oi[2] and not (rows[0] <= oi[2][1] and oi[2][0] <= rows[1]):
                    continue
                if bool(rows) != bool(oi[2]):
                    continue
                r["review"] = o["review"]
                carried += 1
                del unused[k]
                break
    return carried


def short_tape(t: str) -> str:
    return t.replace("hi8_", "")


GAP_KINDS = ("line", "band")       # events a recording gap's still frames are set aside for
_GAPS: dict[str, tuple[tuple, list[dict]]] = {}


def tape_gaps(folder: str) -> list[dict]:
    """The recording breaks the DVD comparison found in a tape folder
    (verdicts.json), each with its last and first good DV frames and the
    two captures' frame maps between them (k black, g grey, ...). Read once
    per version of the file."""
    path = os.path.join(folder, "verdicts.json")
    try:
        st = os.stat(path)
    except OSError:
        return []
    sig = (st.st_size, st.st_mtime_ns)
    if path in _GAPS and _GAPS[path][0] == sig:
        return _GAPS[path][1]
    try:
        with open(path, encoding="utf-8") as fh:
            results = json.load(fh).get("results") or []
    except (OSError, ValueError, AttributeError):
        results = []
    gaps, seen = [], set()
    for r in results:
        b = r.get("break") or {}
        if not b.get("dv_map") or int(b.get("dv_between_flat") or 0) < cls.BREAK_MIN_FLAT:
            continue
        key = (int(b["dv_last_good"]), int(b["dv_first_good"]))
        if key not in seen:
            seen.add(key)
            gaps.append({"last": key[0], "first": key[1], "dv": b["dv_map"], "dvd": b.get("dvd_map") or ""})
    _GAPS[path] = (sig, gaps)
    return gaps


def on_tape_gap(r: dict, gaps: list[dict]) -> bool:
    """Whether finding `r` is a line or band on the still frames of a gap
    on the tape: every one of its frames lies between a break's last and
    first good frames, flat (black or grey) in the DV, and flat in the DVD
    at the same moment -- counted from the DVD's last good frame and from
    its first, by the offset either side. A DV flat where the DVD has a
    picture is a signal lost in this capture, damage, and stays listed."""
    if r.get("type") not in GAP_KINDS:
        return False
    try:
        f0 = int(r["dv_frame"])
        f1 = f0 + int(r.get("frames") or 1) - 1
    except (KeyError, TypeError, ValueError):
        return False
    for g in gaps:
        if not (g["last"] < f0 and f1 < g["first"]):
            continue
        n, m = len(g["dv"]), len(g["dvd"])
        flat = True
        for f in range(f0, f1 + 1):
            i = f - g["last"] - 1
            if not (0 <= i < n) or g["dv"][i] not in "gk" \
                    or any(not (0 <= j < m) or g["dvd"][j] not in "gk" for j in (i, m - (n - i))):
                flat = False
                break
        if flat:
            return True
    return False


def gap_line(aside: list[dict]) -> str:
    """One sentence on the findings left out of the plans as lying on a
    recording gap's still frames (on_tape_gap)."""
    where = ", ".join(f"{short_tape(r['tape'])} {r['dv_time']}" for r in aside[:6])
    return (f"Set aside: {len(aside)} finding(s) on the still frames of a recording gap -- the tape stopped, and "
            f"neither the DV nor the DVD has a picture there: {where}" + (", ..." if len(aside) > 6 else "") + ".")


def plan_rows(root: str) -> list[dict]:
    """Every finding of every published tape folder, each row carrying its
    tape and an integer severity. A tape whose folder has stepped aside as
    <tape>.previous (a publish interrupted before the new folder took its
    place) is read from there under its own name, so its items -- and the
    ticks on them -- do not vanish from the plans in the meantime. Every
    finding, the ones the plans do not list (listed_rows) included: a
    decision is recorded against all of them."""
    rows = []
    for f in sorted(glob.glob(os.path.join(root, "*", "findings.tsv"))):
        tape = os.path.basename(os.path.dirname(f))
        if tape.endswith(".building"):                     # a rebuild in progress
            continue
        if tape.endswith(".previous"):
            tape = tape[:-len(".previous")]
            if os.path.isdir(os.path.join(root, tape)):
                continue
        _, found = read_findings(f)
        for r in found:
            r["tape"] = tape
            r["sev"] = int(r["severity"] or 0)
            rows.append(r)
    return rows


def listed_rows(root: str, rows: list[dict] | None = None, set_aside: list | None = None) -> list[dict]:
    """The findings the plans, the review pages and the counts list: every
    one (`rows`, else plan_rows) but a line or band on a recording gap's
    still frames (on_tape_gap) that nobody has decided -- neither capture
    has a picture there -- which goes into `set_aside`, when given. One a
    plan or the ledger holds a decision or a note for stays: someone judged
    it, and it is shown with what they said."""
    rows = plan_rows(root) if rows is None else rows
    gaps: dict[str, list[dict]] = {}
    on_gap = []
    for r in rows:
        if r.get("type") not in GAP_KINDS:
            continue
        if r["tape"] not in gaps:
            folder = os.path.join(root, r["tape"])
            gaps[r["tape"]] = tape_gaps(folder if os.path.isdir(folder) else folder + ".previous")
        if gaps[r["tape"]] and on_tape_gap(r, gaps[r["tape"]]):
            on_gap.append(r)
    if not on_gap:
        return rows
    plans = shared_decisions(root)
    held = {item_key(r) for r in on_gap
            if (d := plans.get(item_key(r))) is not None and (d.marks or d.note.strip())}
    held |= set(ledger_decisions(root, on_gap, {}))
    hidden = {id(r) for r in on_gap if item_key(r) not in held}
    if set_aside is not None:
        set_aside.extend(r for r in on_gap if id(r) in hidden)
    return [r for r in rows if id(r) not in hidden]


# What a reviewer decides under a plan item: the repair to make, or to leave
# the moment alone. The item's own proposal comes first; a splice is offered
# only where a donor is clean at the moment, because nothing else can be
# spliced from. A plan written before these labels offered agree/disagree.
DECIDE_PREFIX = "  - decide: "
NOTE_PREFIX = "  - note:"
DEFAULT_ACTIONS = ("recapture", "repair", "ignore")
# Every finding's boxes, in one order that never changes: a box stays where
# it was from one finding to the next, whatever the finding proposes.
BOX_ORDER = ("splice", "recapture", "repair", "ignore", "undecided", "misaligned")
# "undecided" is a mark, not a decision: ticked when in doubt, it keeps the
# finding among those still to decide, so the next pass brings it back.


class Decision(NamedTuple):
    """An item's marks (the boxes ticked) and the note written under it."""
    marks: tuple[str, ...]
    note: str


ALIGNMENT_MARK = "misaligned"


def decide_actions(r: dict) -> tuple[str, ...]:
    """The boxes offered under a finding, always in BOX_ORDER: splice where
    another capture holds the moment (or the build proposed one), recapture,
    repair, ignore, undecided (to bring it back in the next pass), and on
    every one a box to say the DV and DVD rows are
    not the same moment -- the verdict rests on the alignment, and
    disagreeing with it is a finding of its own, not a note. What the
    finding proposes is marked (proposed_box), not moved."""
    splice = r.get("action") == "splice" or bool(r.get("donor_file") and r.get("donor_time"))
    return tuple(b for b in BOX_ORDER if b != "splice" or splice)


def proposed_box(r: dict) -> str | None:
    """The box a finding's proposal is: its own action, or ignore for one
    that proposes nothing be done (MINOR, ACCEPT, DISMISS); None for one
    that proposes no action (INSPECT, MISSED)."""
    action = r.get("action")
    if action in ("splice", "recapture", "repair"):
        return action
    return "ignore" if action in ("minor", "accept", "dismiss") else None


def parse_decide(line: str) -> Decision:
    """The marks of a decision line and whatever was typed after the last
    box (a note written there rather than on the note line)."""
    body = line.split("decide:", 1)[1]
    marks, end = [], 0
    for m in re.finditer(r"\[([ xX])\]\s*([A-Za-z-]+)", body):
        if m.group(1).lower() == "x":
            marks.append(m.group(2).lower())
        end = m.end()
    return Decision(tuple(marks), body[end:].strip())


def decide_block(actions: tuple[str, ...] = DEFAULT_ACTIONS, dec: Decision | None = None,
                 proposed: str | None = None) -> list[str]:
    """The two lines under an item: the boxes to tick and the note line,
    carrying `dec`'s marks and note. A mark the item no longer offers -- a
    splice whose donor is gone, or "agree"/"disagree" from a plan written
    before these labels -- is not dropped: "agree" ticks what the item
    proposes (`proposed`, where known), and anything else is said in the note."""
    marks = set(dec.marks) if dec else set()
    agreed = "agree" in marks and proposed in actions
    if agreed:
        marks.add(proposed)
    note = dec.note if dec else ""
    lost = [m for m in (dec.marks if dec else ()) if m not in actions and not (m == "agree" and agreed)]
    if lost:
        note = f"(marked {', '.join(lost)} under the earlier labels) {note}".rstrip()
    return [DECIDE_PREFIX + "  ".join(("[x] " if a in marks else "[ ] ") + a for a in actions),
            (NOTE_PREFIX + " " + note).rstrip()]


def fallback_repair(r: dict, short: bool = False) -> str:
    """What is left for a DV-only finding if a recapture is damaged there
    too (judge_dropouts.fallback_repair, from a findings row)."""
    return cls.fallback_repair(r["type"], int(r["frames"] or 1), r.get("field"), r.get("rows"), short)


def clip(text: str, n: int = 160) -> str:
    """`text` cut to fit a plan line, on a word boundary and marked.

    Cutting to a fixed number of characters ends a line mid-word, which
    reads as though the tool had something more to say and lost it -- and
    a sentence that stops at "a candidate until the donor frame" has lost
    the part that decides the action."""
    text = text.strip()
    if len(text) <= n:
        return text
    head = text[:n - 3]                  # the mark has to fit inside n too
    cut = head.rfind(" ")
    return (head[:cut] if cut > n // 2 else head).rstrip(" ,;") + "..."


def plan_links(r: dict) -> str:
    """The finding's stills as links from the plan's directory, the rows
    still first (it is the one to open for a line or field event), each
    named by what it shows."""
    order = [("_donor_rows.png", "donor rows"), ("_donor.png", "donor"), ("_rows.png", "rows"), ("_missed.png", "missed")]
    rank = {"rows": 0, "frames": 1, "donor rows": 2, "donor": 3, "missed": 4}

    def name(x):
        return next((n for suffix, n in order if x.endswith(suffix)), "frames")
    parts = sorted((x for x in r["stills"].split(";") if x), key=lambda x: rank[name(x)])
    links = [f"[{name(x)}]({r['tape']}/{x})" for x in parts]
    return " · ".join(links) if links else f"`{r['tape']}/`"


def item_key(r: dict, tape: bool = True) -> str:
    """The text an item's line opens with, before its links: what names the
    event in both plans (see _identity), and what the review GUI saves a
    decision under."""
    who = f"{short_tape(r['tape'])}  " if tape else ""
    if r.get("action") == "missed":
        return f"{who}{r['dv_time']}"
    what = f"{r['type']} rows {r['rows']}" if r["rows"] else r["type"]
    return f"{who}{r['dv_time']}  {what} ({r['frames']} frame(s))"


def plan_item(r: dict, details: list[str] = (), tape: bool = True, suffix: str = "") -> str:
    """One plan item: the event with its stills as links, then nested
    bullets -- `details`, what found it, the boxes the finding offers and a
    note line. `tape` names the tape on the line; `suffix` follows the
    links."""
    lines = [f"- {item_key(r, tape)} -- {plan_links(r)}{suffix}"]
    lines += [f"  - {d}" for d in details]
    lines += [f"  - found by: {clip(r['source'])}"] + decide_block(decide_actions(r), proposed=proposed_box(r))
    return "\n".join(lines)


def repair_if_recapture_fails(r: dict) -> str:
    """The detail line naming what is left if a recapture is damaged at
    the moment too."""
    return f"repair if the recapture fails here: {fallback_repair(r)}"


NOTHING_TO_RECAPTURE = "## Nothing to recapture"
# REVIEW_PLAN.md files its items under one heading per tape; each item names
# its tape on its own line, so its identity is the item alone, as it was
# when the plan was filed by step.
TAPE_HEADING = "## Tape "

# What each action proposes, as the first line under an item.
ACTION_LABELS = {
    "splice": "SPLICE -- DV only; another capture is clean here, so splice from it",
    "recapture": "RECAPTURE -- DV only, and no clean capture to splice from",
    "repair": "REPAIR -- on the tape: the DVD has it too; a single-field fill can mend it",
    "inspect": "INSPECT -- the classifier could not decide; compare the two rows",
    "missed": "MISSED -- a moment you marked, with nothing detected on its frame",
    "minor": "MINOR -- nothing to do proposed (the top line of the picture, in the overscan)",
    "accept": "ACCEPT -- nothing to do proposed (on the tape, whole frame: a recording break or tape damage)",
    "dismiss": "DISMISS -- nothing to do proposed (the same pictures on both transfers)",
}
DECIDED_ACTIONS = ("splice", "recapture", "repair", "inspect", "missed")


def _heading(line: str) -> str:
    """A plan heading's stable part: the text before " -- " (a tape heading
    counts its moments after it, and the count changes)."""
    return line.split(" -- ")[0].strip()


def _identity(section: str, item: str) -> str:
    """Which event a plan item is about, independent of the heading it is
    filed under. A rebuild moves an item between steps whenever the
    classifier or a donor changes its action -- Step 2 to Step 1 once a
    donor is found clean, to Step 3 once the DVD is seen to share the
    damage -- and the reviewer's decision belongs to the moment, not to the
    step, so it must survive the move. Under a tape's heading
    (RECAPTURE_PLAN.md) the tape is named there rather than on the item,
    which is why it is put back: the same event then has the same identity
    in both plans, and a decision marked in either reaches the other."""
    if not section.startswith("## ") or section.startswith(("## Step ", TAPE_HEADING)) \
            or section in (NOTHING_TO_RECAPTURE, CONFIRMED_HEADING):
        return item
    return f"{section[3:]}  {item}"


def plan_decisions(path: str) -> dict[str, Decision]:
    """The marks and note of every decided item of a plan, by the event it
    is about (_identity) rather than the heading it sits under. A plan
    written before the decision lines, with "- [x]" ticks, reads as
    agreeing with what the item proposes. Items nobody has touched are
    left out, as is a plan that does not exist."""
    return {k: d for k, d in plan_items(path).items() if d}


def plan_items(path: str) -> dict[str, Decision | None]:
    """Every item of a plan by the event it is about (_identity), with its
    decision, or None for one nobody has decided (or whose decision was
    cleared); {} for a plan that does not exist."""
    def blocks(lines):
        section, key, dec = "", None, None
        for line in lines:
            if line.startswith("## "):
                if key:
                    yield section, key, dec
                section, key, dec = _heading(line), None, None
            elif line.startswith("- "):
                if key:
                    yield section, key, dec
                head = line[2:]
                dec = None
                if head.startswith("[x] "):
                    dec = Decision(("agree",), "")
                key = head[4:] if head.startswith(("[ ] ", "[x] ")) else head
                key = key.split(" -- ")[0].strip()
            elif line.lstrip().startswith(("- decide:", "decide:")) and key:
                marked = parse_decide(line)
                if marked.marks or marked.note:
                    dec = marked        # an untouched line does not undo an old-style tick
            elif line.lstrip().startswith(("- note:", "note:")) and key:
                note = line.split("note:", 1)[1].strip()
                if note:      # a note alone, with no box ticked, is still a decision to keep
                    dec = Decision(dec.marks if dec else (), f"{dec.note} {note}".strip() if dec else note)
        if key:
            yield section, key, dec
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        return {_identity(sec, key): dec for sec, key, dec in blocks(l.rstrip("\n") for l in fh)}


def write_decided(path: str, out: list[str], extra: dict[str, Decision] | None = None) -> None:
    """Write a plan, keeping the decisions of the one it replaces: the
    marks and note of an event that comes back are carried onto the boxes
    its item offers now, wherever the rebuild has filed it. `extra` are
    decisions keyed the same way that override the plan's own -- the other
    plan's marks on the moments both list."""
    kept = plan_decisions(path)
    kept.update(extra or {})
    lines = "\n".join(out).split("\n")
    section, key = "", None
    for i, line in enumerate(lines):
        if line.startswith("## "):
            section, key = _heading(line), None
        elif line.startswith("- "):
            key = line[2:].split(" -- ")[0].strip()
        elif line.startswith(DECIDE_PREFIX) and key and _identity(section, key) in kept:
            actions = tuple(m.group(1).lower() for m in re.finditer(r"\[[ xX]\]\s*([A-Za-z-]+)", line))
            block = decide_block(actions, kept[_identity(section, key)])
            lines[i] = block[0]
            if i + 1 < len(lines) and lines[i + 1].startswith(NOTE_PREFIX):
                lines[i + 1] = block[1]
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines))


def set_decision(path: str, key: str, dec: Decision) -> bool:
    """Write one item's marks and note into a plan file, in place: the item
    whose event is `key` (_identity) gets the boxes it already offers, with
    `dec`'s ticked, and its note line. Everything else in the file is left
    as it is, so a reviewer editing another part of it loses nothing. Marks
    it does not offer are refused. Returns whether the item is in the file."""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    section, current, found = "", None, False
    for i, line in enumerate(lines):
        if line.startswith("## "):
            section, current = _heading(line), None
        elif line.startswith("- "):
            current = _identity(section, line[2:].split(" -- ")[0].strip())
        elif line.startswith(DECIDE_PREFIX) and current == key:
            offered = tuple(m.group(1).lower() for m in re.finditer(r"\[[ xX]\]\s*([A-Za-z-]+)", line))
            stray = [m for m in dec.marks if m not in offered]
            if stray:
                raise ValueError(f"{key}: not offered here: {', '.join(stray)}")
            note = " ".join(dec.note.split())
            block = decide_block(offered, Decision(tuple(dec.marks), note))
            lines[i] = block[0]
            if i + 1 < len(lines) and lines[i + 1].startswith(NOTE_PREFIX):
                lines[i + 1] = block[1]
            else:
                lines.insert(i + 1, block[1])
            found = True
            break
    if found:
        _write_text(path, "\n".join(lines))
    return found


def _write_text(path: str, text: str) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    fd, temporary = tempfile.mkstemp(prefix=".plan.", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.chmod(temporary, 0o664)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def shared_decisions(root: str) -> dict[str, Decision]:
    """Both plans' marks as one set, keyed by the event each is about, so a
    moment decided in either plan is decided in both. Where the plans
    disagree on a moment the plan edited last is believed, and the
    disagreement is printed. Two plans showing the same time -- written
    within one tick of the clock that stamps files -- REVIEW_PLAN.md is
    believed: a build writes it last, and decisions are made in it."""
    review, recap = os.path.join(root, "REVIEW_PLAN.md"), os.path.join(root, "RECAPTURE_PLAN.md")

    def mtime(p):
        return os.path.getmtime(p) if os.path.exists(p) else 0.0
    first, second = (recap, review) if mtime(recap) <= mtime(review) else (review, recap)
    merged = plan_decisions(first)
    for k, d in plan_decisions(second).items():
        if k in merged and merged[k] != d:
            print(f"  {k}: the plans disagree; keeping the one edited last "
                  f"({', '.join(d.marks) or 'no box ticked'})")
        merged[k] = d
    return merged


# ---------------------------------------------------------------- confirmed defects
# A splice, recapture or repair decision says the defect is real: it was
# seen in the stills and needs work. That must not depend on the next build
# finding the defect again -- a changed threshold, a cluster split
# differently or a moved boundary all make an event come back a frame or two
# off, or not at all, and a plan item that does not come back takes its
# decision with it. So every such decision is also kept in
# confirmed_defects.tsv at the tree's root, with the finding it was made on
# and copies of its stills under confirmed/, outside the tape folders a
# rebuild replaces. A plan is written with each confirmed defect's decision
# on the finding that matches it -- the same tape and kind within
# CONFIRMED_MATCH_FRAMES, on overlapping rows -- and with those no finding
# matches listed under CONFIRMED_HEADING, still decided. An ignore is not
# kept: deciding a confirmed defect "ignore", or clearing its boxes in the
# review page, withdraws it.
CONFIRMED = "confirmed_defects.tsv"
CONFIRMED_STILLS = "confirmed"
CONFIRMING_MARKS = ("splice", "recapture", "repair")
CONFIRMED_MATCH_FRAMES = REVIEW_MATCH_FRAMES
CONFIRMED_HEADING = "## Confirmed defects this build did not find"
CONFIRMED_COLUMNS = ["key", "tape", "dv_frame", "dv_time", "type", "rows", "frames", "marks", "note",
                     "decided_at", "stills", "finding"]


def read_confirmed(root: str) -> list[dict]:
    """The confirmed defects of a tree, oldest decision first."""
    path = os.path.join(root, CONFIRMED)
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as fh:
        return list(csv.DictReader((l for l in fh if not l.startswith("#")), delimiter="\t",
                                   quoting=csv.QUOTE_NONE))


def write_confirmed(root: str, entries: list[dict]) -> None:
    lines = ["# Confirmed defects: every splice, recapture and repair decided in the plans,",
             "# kept whatever a rebuild finds. Written by build_dropout_findings.py and",
             "# decide_dropouts_gui.py; withdraw one by deciding it ignore.",
             "\t".join(CONFIRMED_COLUMNS)]
    for e in entries:
        lines.append("\t".join(" ".join(str(e.get(c, "") or "").split("\t")) for c in CONFIRMED_COLUMNS))
    _write_text(os.path.join(root, CONFIRMED), "\n".join(lines) + "\n")


def _confirmed_identity(e: dict):
    """(tape, type, start frame, rows or None) of a confirmed defect or a
    findings row, or None."""
    ident = _row_identity(e)
    return None if ident is None else (e.get("tape"),) + ident


def _same_defect(a, b, tolerance: int) -> bool:
    if a is None or b is None or a[0] != b[0] or a[1] != b[1] or abs(a[2] - b[2]) > tolerance:
        return False
    if bool(a[3]) != bool(b[3]):
        return False
    return not a[3] or (a[3][0] <= b[3][1] and b[3][0] <= a[3][1])


def match_confirmed(entries: list[dict], rows: list[dict]) -> dict[int, dict]:
    """Which finding each confirmed defect is now, by index into `entries`:
    each finding used once, exact frames settled before near ones, as
    carry_reviews does."""
    found: dict[int, dict] = {}
    taken: set[int] = set()
    idents = [_confirmed_identity(r) for r in rows]
    for tolerance in (0, CONFIRMED_MATCH_FRAMES):
        for i, e in enumerate(entries):
            if i in found:
                continue
            ei = _confirmed_identity(e)
            for j, ri in enumerate(idents):
                if j not in taken and _same_defect(ei, ri, tolerance):
                    found[i] = rows[j]
                    taken.add(j)
                    break
    return found


def _keep_stills(root: str, r: dict) -> str:
    """Copy a finding's stills under confirmed/<tape>/, where a rebuild does
    not reach; returns their names as the findings list them."""
    kept = []
    for name in (x for x in (r.get("stills") or "").split(";") if x):
        src = os.path.join(root, r["tape"], name)
        dst = os.path.join(root, CONFIRMED_STILLS, r["tape"], name)
        if os.path.exists(src) and not os.path.exists(dst):
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
        if os.path.exists(dst):
            kept.append(name)
    return ";".join(kept)


def apply_confirmation(root: str, entries: list[dict], key: str, dec: Decision,
                       rows: list[dict], paired: dict[int, dict] | None = None) -> bool:
    """Bring `entries` into line with one plan decision: a splice, recapture
    or repair records (or updates) the confirmed defect it is about; any
    other decision withdraws it. The item is found among `rows` by its key,
    and its confirmed defect is the one paired with that finding
    (match_confirmed: one to one, so a neighbouring defect a frame away is
    never mistaken for it) or, for an item listed under CONFIRMED_HEADING,
    the one of that key. `paired` maps id(entry) to its finding, kept up to
    date here; it is worked out when not given. Returns whether anything
    changed."""
    if paired is None:
        paired = {id(entries[i]): r for i, r in match_confirmed(entries, rows).items()}
    row = next((r for r in rows if item_key(r) == key), None)
    mine = [i for i, e in enumerate(entries)
            if e.get("key") == key or (row is not None and paired.get(id(e)) is row)]
    confirming = [m for m in dec.marks if m in CONFIRMING_MARKS]
    if not confirming:
        for i in reversed(mine):
            paired.pop(id(entries[i]), None)
            del entries[i]
        return bool(mine)
    marks, note = ",".join(dec.marks), " ".join(dec.note.split())
    if mine:
        e = entries[mine[0]]
        if e.get("marks") == marks and e.get("note") == note:
            return False
        e.update(marks=marks, note=note, decided_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
        return True
    if row is None or row in paired.values():
        return False
    entry = {
        "key": key, "tape": row["tape"], "dv_frame": row.get("dv_frame", ""), "dv_time": row.get("dv_time", ""),
        "type": row.get("type", ""), "rows": row.get("rows", ""), "frames": row.get("frames", ""),
        "marks": marks, "note": note,
        "decided_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "stills": _keep_stills(root, row),
        "finding": json.dumps({k: v for k, v in row.items() if k != "sev"}, ensure_ascii=False),
    }
    entries.append(entry)
    paired[id(entry)] = row
    return True


def confirm_decision(root: str, key: str, dec: Decision) -> None:
    """Record one decision just made (the review page's) in the ledger."""
    entries = read_confirmed(root)
    if apply_confirmation(root, entries, key, dec, plan_rows(root)):
        write_confirmed(root, entries)


def record_plan_decisions(root: str, rows: list[dict] | None = None) -> int:
    """Bring the ledger into line with the decisions in both plans, against
    the findings they were made on: run before a plan is rewritten and
    before a rebuild replaces a tape folder, so a decision typed into a
    plan by hand is kept as well. Items nobody has decided are left alone.
    Returns how many confirmed defects the ledger holds."""
    rows = plan_rows(root) if rows is None else rows
    record_review_ledger(root, rows)
    entries = read_confirmed(root)
    paired = {id(entries[i]): r for i, r in match_confirmed(entries, rows).items()}
    changed = False
    for key, dec in shared_decisions(root).items():
        changed |= apply_confirmation(root, entries, key, dec, rows, paired)
    if changed:
        write_confirmed(root, entries)
    return len(entries)


# ---------------------------------------------------------------- decision ledger
# Every decision on every item -- ignore, misaligned, undecided and a note as
# much as a splice, recapture or repair -- is kept in REVIEW_LEDGER with the
# event it was made on. A plan carries a decision only to an item whose text
# is the same, and a rebuild that finds an event a row wider, a frame longer
# or a frame earlier writes different text, which would leave the decision
# behind; an event a build does not find at all is not in the plan to carry
# it. From the ledger a decision goes back to its event (match_by_event)
# whatever the item now says, and one whose event a build did not find waits
# there for it to come back.
REVIEW_LEDGER = "review_decisions.tsv"
REVIEW_LEDGER_COLUMNS = ["key", "tape", "dv_frame", "dv_time", "type", "rows", "frames", "marks", "note", "decided_at",
                         "shown", "proposed", "verdict", "source"]
LOOSE_FRAMES = 2            # a run of frames this close to a decided one, same kind, is the same event


def read_review_ledger(root: str) -> list[dict]:
    path = os.path.join(root, REVIEW_LEDGER)
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as fh:
        return list(csv.DictReader((l for l in fh if not l.startswith("#")), delimiter="\t",
                                   quoting=csv.QUOTE_NONE, escapechar="\\"))


def write_review_ledger(root: str, entries: list[dict]) -> None:
    path = os.path.join(root, REVIEW_LEDGER)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as fh:
        fh.write("# Every review decision, with the event it was made on, kept whatever a rebuild\n"
                 "# finds: a plan item with no decision takes the one made on its event. Written by\n"
                 "# build_dropout_findings.py whenever the plans are; edit the plans, not this file.\n")
        w = csv.DictWriter(fh, REVIEW_LEDGER_COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                           lineterminator="\n", extrasaction="ignore")
        w.writeheader()
        for e in sorted(entries, key=lambda e: (e["tape"], int(e.get("dv_frame") or 0), e["key"])):
            # A tab or line break would break the row; the key's own double
            # spaces are kept, since it must equal the item's key exactly.
            w.writerow({k: str(e.get(k, "")).replace("\t", " ").replace("\n", " ") for k in REVIEW_LEDGER_COLUMNS})
    os.replace(tmp, path)


def _event_span(r: dict):
    ident = _confirmed_identity(r)
    if ident is None:
        return None
    try:
        n = max(1, int(r.get("frames") or 1))
    except ValueError:
        n = 1
    return ident, ident[2], ident[2] + n - 1


def match_by_event(entries: list[dict], rows: list[dict]) -> dict[int, tuple[dict, str]]:
    """Which finding each entry (a recorded decision, keyed and described as
    a findings row is) is about now, by index into `entries`, each finding
    used once: the same item key first; then the same kind on the same tape
    starting on the same frame, then within REVIEW_MATCH_FRAMES, its rows
    overlapping; then a run of frames overlapping the recorded one within
    LOOSE_FRAMES. The second element says which."""
    found: dict[int, tuple[dict, str]] = {}
    taken: set[int] = set()
    keys: dict[str, int] = {}
    for j, r in enumerate(rows):
        keys.setdefault(item_key(r), j)
    for i, e in enumerate(entries):
        j = keys.get(e.get("key", ""))
        if j is not None and j not in taken:
            found[i] = (rows[j], "same item")
            taken.add(j)
    spans = [_event_span(r) for r in rows]
    for tol, how in ((0, "same frame"), (REVIEW_MATCH_FRAMES, f"within {REVIEW_MATCH_FRAMES} frames")):
        for i, e in enumerate(entries):
            if i in found:
                continue
            ei = _confirmed_identity(e)
            for j, sp in enumerate(spans):
                if j not in taken and sp and _same_defect(ei, sp[0], tol):
                    found[i] = (rows[j], how)
                    taken.add(j)
                    break
    for i, e in enumerate(entries):
        es = _event_span(e)
        if i in found or es is None:
            continue
        ei, a, b = es
        for j, sp in enumerate(spans):
            if j in taken or not sp:
                continue
            ri, c, d = sp
            if ri[0] == ei[0] and ri[1] == ei[1] and c <= b + LOOSE_FRAMES and a <= d + LOOSE_FRAMES \
                    and (not ei[3] or not ri[3] or (ei[3][0] <= ri[3][1] and ri[3][0] <= ei[3][1])):
                found[i] = (rows[j], "overlapping frames")
                taken.add(j)
                break
    return found


def record_review_ledger(root: str, rows: list[dict]) -> int:
    """Bring the decision ledger into line with both plans: every decided
    item's decision is kept with its event, replacing any made earlier on
    the same event; one cleared from an item REVIEW_PLAN.md still lists is
    withdrawn. Entries whose event the plans do not list are left alone.
    Returns how many decisions the ledger holds."""
    entries = read_review_ledger(root)
    decided = shared_decisions(root)
    listed = plan_items(os.path.join(root, "REVIEW_PLAN.md"))
    by_key = {item_key(r): r for r in rows}
    owner = {id(r): i for i, (r, _) in match_by_event(entries, rows).items()}
    keep = [True] * len(entries)
    fresh: dict[str, dict] = {}
    for key, r in by_key.items():
        dec = decided.get(key)
        mine = owner.get(id(r))
        if dec is None:
            # Listed with no decision, where the ledger holds one this very
            # item has shown (settle_review_ledger): cleared in the plan, so
            # withdrawn. One the plan has not yet shown -- just restored, say
            # -- is not a decision anyone cleared.
            if key in listed and mine is not None and entries[mine]["key"] == key \
                    and entries[mine].get("shown") == "yes":
                keep[mine] = False
            continue
        marks, note = ",".join(dec.marks), " ".join(dec.note.split())
        if mine is not None:
            old = entries[mine]
            keep[mine] = False
            if old["key"] == key and old.get("marks") == marks and " ".join((old.get("note") or "").split()) == note:
                # The same decision: it keeps the proposal it was made on, so
                # a re-judge that changes the proposal shows as a change. One
                # recorded before proposals were kept takes today's.
                fresh[key] = dict(old, shown="yes", proposed=old.get("proposed") or r.get("action", ""),
                                  verdict=old.get("verdict") or r.get("verdict", ""))
                continue
        fresh[key] = ledger_entry(key, r, marks, note, "plan")
    out = [e for i, e in enumerate(entries) if keep[i] and e["key"] not in fresh] + list(fresh.values())
    if out != entries:
        write_review_ledger(root, out)
    return len(out)


def settle_review_ledger(root: str, rows: list[dict]) -> None:
    """After REVIEW_PLAN.md is written: each ledger entry the plan now shows
    -- its event's item carries its decision -- takes that item's key and
    event and is marked shown. From then on an empty item is a decision
    cleared, and one carried to an event under other text answers to the
    item's own key."""
    entries = read_review_ledger(root)
    shown = plan_decisions(os.path.join(root, "REVIEW_PLAN.md"))
    out = list(entries)
    changed = False
    for i, (r, _) in match_by_event(entries, rows).items():
        e, key = entries[i], item_key(r)
        dec = shown.get(key)
        if dec is None or ",".join(dec.marks) != (e.get("marks") or "") \
                or " ".join(dec.note.split()) != " ".join((e.get("note") or "").split()):
            continue
        settled = dict(e, key=key, tape=r["tape"], dv_frame=r.get("dv_frame", ""), dv_time=r.get("dv_time", ""),
                       type=r.get("type", ""), rows=r.get("rows", ""), frames=r.get("frames", ""), shown="yes")
        if settled != e:
            out[i] = settled
            changed = True
    if changed:
        write_review_ledger(root, out)


def decided_events(root: str, tape: str) -> list[dict]:
    """The ledger's decisions on `tape` as the judge takes them (--decided):
    each decision's event -- first frame, frames, kind -- and its marks."""
    return [{"frame": int(e["dv_frame"]), "frames": int(e.get("frames") or 1), "type": e.get("type", ""),
             "marks": e.get("marks", "")}
            for e in read_review_ledger(root) if e.get("tape") == tape and (e.get("dv_frame") or "").isdigit()]


def decisions_for_judge(root: str, tape: str) -> list[dict]:
    """decided_events, once the plans' decisions -- a box ticked or cleared
    by hand in a plan as well -- are in the ledger (record_plan_decisions):
    the judge lists by the decisions the plans hold now."""
    record_plan_decisions(root)
    return decided_events(root, tape)


def ledger_entry(key: str, r: dict, marks: str, note: str, source: str) -> dict:
    """A decision as the ledger keeps it: the event (finding `r`), the marks
    and note, the proposal and verdict it was made on, and where it was
    recorded from (`source`): "page" for one made or kept on the review page,
    whose proposal nothing later replaces; "plan" for one found in a plan."""
    return {"key": key, "tape": r["tape"], "dv_frame": r.get("dv_frame", ""),
            "dv_time": r.get("dv_time", ""), "type": r.get("type", ""), "rows": r.get("rows", ""),
            "frames": r.get("frames", ""), "marks": marks, "note": note,
            "decided_at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "shown": "yes",
            "proposed": r.get("action", ""), "verdict": r.get("verdict", ""), "source": source}


def note_decision(root: str, key: str, dec: Decision) -> None:
    """Keep one decision just made on the review page in the ledger at once,
    on the proposal it was made on: deciding a finding again -- the same
    boxes or others -- answers a change in what it proposes. A decision
    cleared is withdrawn."""
    r = next((x for x in plan_rows(root) if item_key(x) == key), None)
    if r is None:
        return
    entries = [e for e in read_review_ledger(root) if e["key"] != key]
    marks, note = ",".join(dec.marks), " ".join(dec.note.split())
    if marks or note:
        entries.append(ledger_entry(key, r, marks, note, "page"))
    write_review_ledger(root, entries)


def amend_decision(root: str, key: str, dec: Decision) -> None:
    """Keep in the ledger at once what a blink wrote onto an item -- a
    sentence on its note, a misaligned mark set or cleared -- without making
    it a decision of its own: an entry already held keeps the proposal and
    verdict it was decided on, and where it was recorded from. An item the
    ledger holds nothing for is recorded as note_decision records one."""
    entries = read_review_ledger(root)
    held = next((e for e in entries if e["key"] == key), None)
    marks, note = ",".join(dec.marks), " ".join(dec.note.split())
    if held is None or not (marks or note):
        note_decision(root, key, dec)
        return
    if held.get("marks") == marks and " ".join((held.get("note") or "").split()) == note:
        return
    held.update(marks=marks, note=note, shown="yes",
                decided_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    write_review_ledger(root, entries)


def proposal_changes(root: str, rows: list[dict]) -> dict[str, dict]:
    """The decided findings whose proposal is not the one they were decided
    on, by item key: {"was": the proposal then, "verdict": the verdict then}."""
    now = {item_key(r): r.get("action", "") for r in rows}
    return {e["key"]: {"was": e["proposed"], "verdict": e.get("verdict", "")}
            for e in read_review_ledger(root)
            if e.get("proposed") and e["key"] in now and now[e["key"]] != e["proposed"]}


def ledger_decisions(root: str, rows: list[dict], decided: dict[str, Decision]) -> dict[str, Decision]:
    """The ledger's decisions for the items `decided` has none for, by
    item key: each recorded decision goes to the finding its event is now
    (match_by_event)."""
    entries = read_review_ledger(root)
    out = {}
    for i, (r, _) in match_by_event(entries, rows).items():
        key = item_key(r)
        if key not in decided:
            e = entries[i]
            out[key] = Decision(tuple(m for m in (e.get("marks") or "").split(",") if m), e.get("note") or "")
    return out


def confirmed_decision(e: dict) -> Decision:
    return Decision(tuple(m for m in e["marks"].split(",") if m), e["note"])


def confirmed_for_plan(root: str, rows: list[dict]) -> tuple[dict[str, Decision], list[dict]]:
    """(the decisions confirmed defects give the findings that match them,
    by item key; the confirmed defects no finding matches)."""
    entries = read_confirmed(root)
    found = match_confirmed(entries, rows)
    decided = {item_key(r): confirmed_decision(entries[i]) for i, r in found.items()}
    return decided, [e for i, e in enumerate(entries) if i not in found]


def confirmed_section(entries: list[dict], marks: tuple[str, ...] = CONFIRMING_MARKS) -> list[str]:
    """CONFIRMED_HEADING and its items: the confirmed defects no finding of
    this build matches whose marks include one of `marks`, each still
    decided, its stills linked from where they were kept."""
    shown = [e for e in entries if any(m in marks for m in e["marks"].split(","))]
    if not shown:
        return []
    out = [CONFIRMED_HEADING, "",
           "Decided splice, recapture or repair on an earlier build, and so confirmed by eye,",
           f"but no finding of this build is the same kind within {CONFIRMED_MATCH_FRAMES} frames on the same rows:",
           "it may have moved further than that, or this build does not detect it. The",
           "decision stands; tick ignore to withdraw it.", ""]
    for e in sorted(shown, key=lambda e: (e["tape"], e["dv_time"])):
        links = " · ".join(f"[{n}]({CONFIRMED_STILLS}/{e['tape']}/{n})" for n in e["stills"].split(";") if n)
        out.append(f"- {e['key']} -- {links or 'no stills kept'}")
        out.append(f"  - confirmed {e['decided_at'][:10]}; DV frame {e['dv_frame']}")
        out += decide_block(("splice", "recapture", "repair", "ignore"), confirmed_decision(e))
    return out + [""]


def link_recaptures(tape_dir: str) -> int:
    """<tape>/recapture/: the tape's RECAPTURE stills linked together, so
    the moments a recapture must be clean at are viewed in one go. Rebuilt
    from findings.tsv each time; returns the number of stills linked."""
    sub = os.path.join(tape_dir, "recapture")
    if os.path.isdir(sub):
        shutil.rmtree(sub)
    _, rows = read_findings(os.path.join(tape_dir, "findings.tsv"))
    stills = [p for r in rows if r.get("action") == "recapture" for p in r.get("stills", "").split(";") if p]
    if not stills:
        return 0
    os.makedirs(sub)
    for p in stills:
        os.symlink(os.path.join("..", p), os.path.join(sub, os.path.basename(p)))
    return len(stills)


def main_still(r: dict) -> str:
    """The still that shows an event: the frames, else what there is (the
    rows magnified, or a MISSED mark's frames) -- never a donor's."""
    stills = [p for p in r.get("stills", "").split(";") if p]
    plain = [p for p in stills if not p.endswith(("_rows.png", "_donor.png", "_donor_rows.png"))]
    own = [p for p in stills if "_donor" not in p]
    return (plain or own or [""])[0]


def link_timeline(tape_dir: str) -> str:
    """<tape>/timeline/: one still per event of the tape, in the order the
    events occur, whatever their action -- NNNN_ACTION_<still> -- so an
    image viewer pages through the whole tape. Rebuilt from findings.tsv
    each time; returns the first link's name, or "" when there is none."""
    sub = os.path.join(tape_dir, "timeline")
    if os.path.isdir(sub):
        shutil.rmtree(sub)
    _, rows = read_findings(os.path.join(tape_dir, "findings.tsv"))

    def when(r):
        try:
            return (int(r.get("dv_frame") or 0), int(r.get("index") or 0))
        except ValueError:
            return (0, 0)
    stills = [(r, main_still(r)) for r in sorted(rows, key=when)]
    stills = [(r, p) for r, p in stills if p and os.path.exists(os.path.join(tape_dir, p))]
    if not stills:
        return ""
    os.makedirs(sub)
    names = []
    for n, (r, p) in enumerate(stills, 1):
        name = f"{n:04d}_{r['action'].upper()}_{os.path.basename(p)}"
        os.symlink(os.path.join("..", p), os.path.join(sub, name))
        names.append(name)
    return names[0]


def donor_state(d: dict) -> tuple[str, str, str]:
    """What the other capture `d` (donor_check) has on a moment's frames,
    deciding nothing: (its state, the findings' donor note, the donor
    still's heading)."""
    name = tape_of(d["donor"])
    if d["same_frame"]:
        state = (f"damaged on the same frame(s) at {hms(d['donor_secs'])}" if d["pinned"]
                 else f"damaged about here at {hms(d['donor_secs'])} (frames not pinned by picture)")
        return (state, f"{name} {state}: " + ", ".join(f"{k} {t}" for k, t in d["same_events"]),
                "DONOR DAMAGED ON THE SAME FRAME" if d["pinned"] else "DONOR DAMAGED NEAR THE MOMENT, FRAMES NOT PINNED")
    state = (f"clean on the event's frame(s) at {hms(d['donor_secs'])} by this detector" if d["pinned"]
             else f"clean about here at {hms(d['donor_secs'])} by this detector")
    nearby = ", ".join(f"{k} {t}" for k, t in d["donor_events"] if (k, t) not in d["same_events"])
    pin = "" if d["pinned"] else " (the frame could not be pinned by picture; placed by the run of frames before it)"
    return (state, f"{name} {state} (offset {d['offset']:+.3f} s)" + (f", damaged nearby: {nearby}" if nearby else "") + pin,
            "DONOR CLEAN ON THE EVENT'S FRAMES BY THIS DETECTOR" if d["pinned"]
            else "DONOR CLEAN NEAR THE MOMENT, FRAMES NOT PINNED")


def donor_code_hash() -> str:
    """What a donor result and its stills are made by: the judge (which
    draws the stills and reads the frames, with the modules it imports) and
    the donor search here, with the settings it uses."""
    import inspect
    h = hashlib.sha256(cls.judge_hash().encode())
    for f in (donor_check, place_in_donor, locate_run, locate, run_detector, pick_donor, donor_rank,
              on_event_frames, damaged_rows, tape_of, video_blocks, copied_frames):
        h.update(inspect.getsource(f).encode())
    h.update(repr((DONOR_SCAN, DONOR_TOLERANCE, DONOR_WINDOW, LOCATE_RUN, LOCATE_MATCH, LOCATE_WINDOW,
                   ROW_BAND_ARGS)).encode())
    return h.hexdigest()


def donor_event(r: dict) -> tuple:
    """A judged event as its donor result is kept by: frames, kind, rows."""
    return (int(r["start_frame"]), int(r["frame_count"]), r.get("type"), tuple(r["rows"]) if r.get("rows") else None)


def lent_donors(folder: str) -> dict[tuple, dict]:
    """The donor results the tape's last build kept (verdicts.json,
    "donor_reuse" on each result), by donor_event, each with the folder its
    stills and scans are in. The folder that stepped aside as .previous in
    an interrupted publish is read when the published one is missing."""
    for where in (folder, folder + ".previous"):
        try:
            with open(os.path.join(where, "verdicts.json"), encoding="utf-8") as fh:
                results = json.load(fh).get("results") or []
        except (OSError, ValueError, AttributeError):
            continue
        return {donor_event(r): dict(r["donor_reuse"], dir=where) for r in results
                if isinstance(r.get("donor_reuse"), dict) and r.get("start_frame") is not None}
    return {}


def kept_donor(d: dict | None) -> dict | None:
    """A donor result as read back from JSON: its events as (kind, time)."""
    if d is None:
        return None
    return dict(d, donor_events=[tuple(x) for x in d.get("donor_events") or []],
                same_events=[tuple(x) for x in d.get("same_events") or []])


def donor_outcome(row: dict, r: dict, d: dict, decides: bool, dv: str) -> tuple[str, str, str, str]:
    """What the other capture `d` (donor_check) makes of a finding: `row`
    (its findings.tsv row) gets its donor note, and where the donor
    `decides` it -- a DV-only recapture or minor event -- a new action and
    command. (kind -- spliced, agreed, uncertain, shown or "" -- the banner,
    its note, and the donor still's heading.)"""
    kind = ""
    name = tape_of(d["donor"])
    n, f0 = int(r["frame_count"]), int(r["start_frame"])
    pin = "" if d["pinned"] else " (the frame could not be pinned by picture; placed by the run of frames before it)"
    nearby = ", ".join(f"{k} {t}" for k, t in d["donor_events"] if (k, t) not in d["same_events"])
    if not decides:
        # Shown beside the finding, not deciding it: what the other
        # playback has on the event's frames.
        kind = "shown"
        state, row["donor"], heading = donor_state(d)
        banner, note = row["action"], f"{r['verdict']}; the other capture, {name}, is {state}"
    elif d["same_frame"] and d["pinned"]:
        # Both playbacks are damaged on the same frames, and those
        # frames were pinned by picture rather than counted from a
        # run nearby: a third playback is unlikely to differ, so
        # the event is treated as the tape's -- a single-field fill
        # where one field is damaged, an edit otherwise -- and not
        # a recapture. Dropping a recapture is the one conclusion
        # here that cannot be undone by looking again, so it is
        # drawn only when the frames are certain.
        kind = "agreed"
        if row["action"] == "recapture":
            row["action"] = "repair" if cls.fallback_repair(row["type"], n, row["field"], row["rows"], True).startswith("single-field") else "accept"
            row["command"] = ""
        row["donor"] = (f"{name} damaged on the same frame(s) at {hms(d['donor_secs'])}: "
                        + ", ".join(f"{k} {t}" for k, t in d["same_events"])
                        + "; two playbacks agree, so the tape is treated as carrying it")
        banner, note = row["action"], (f"DV only, but {name} is damaged on the same frame: two playbacks agree, "
                                       f"a third is unlikely to differ -- {fallback_repair(row, short=True)}")
        heading = "DONOR DAMAGED ON THE SAME FRAME"
    elif d["same_frame"]:
        # Damaged where the event is, but the donor's frames were
        # placed by the run of pictures before it and are good only
        # to a few frames, so "the same frame" is not established.
        # The recapture stands and the doubt is stated.
        kind = "uncertain"
        row["donor"] = (f"{name} damaged at {hms(d['donor_secs'])}: "
                        + ", ".join(f"{k} {t}" for k, t in d["same_events"])
                        + "; the frame could not be pinned by picture, so this may or may not be the "
                          "same frame -- the recapture stands until the donor's frames are checked by eye")
        banner, note = row["action"], (f"DV only; {name} is damaged about here, but its frames could not be "
                                       f"pinned by picture, so whether the tape carries it is unsettled")
        heading = "DONOR DAMAGED NEAR THE MOMENT, FRAMES NOT PINNED"
    elif row["action"] == "recapture" and d["pinned"]:
        kind = "spliced"
        row["action"] = "splice"
        row["donor"] = (f"{name} clean on the event's frame(s) at {hms(d['donor_secs'])} by this detector "
                        f"(offset {d['offset']:+.3f} s)"
                        + (f", damaged nearby: {nearby}" if nearby else "")
                        + "; a candidate until the donor frames are checked by eye")
        # The frame is pinned by picture; dv_replace_frames.sh's own
        # blink alignment, which runs when --offset is not given,
        # settles it again on the way in.
        row["command"] = (f"{os.path.normpath(os.path.join(HERE, '..', '..', '..', 'dv', 'dv_replace_frames.sh'))} "
                          f"--original {dv} --donor {d['donor']} --glitch-time {hms(float(r['dv_secs']))} "
                          f"--donor-time {hms(d['donor_secs'])} "
                          f"--start-frame {f0} --end-frame {f0 + n - 1} --mode video-only")
        banner, note = "splice", (f"DV only; {name} is clean on this frame"
                                  + (f" (damaged nearby: {nearby})" if nearby else "")
                                  + f": splice candidate, check its frames; if not, {fallback_repair(row, short=True)}")
        heading = "DONOR CLEAN ON THE EVENT'S FRAMES BY THIS DETECTOR"
    elif row["action"] == "recapture":
        # The donor's frames were placed by the run of pictures
        # before the event rather than pinned, so which frames were
        # examined is not certain: neither what was found near the
        # moment nor the absence of it settles anything, and the
        # recapture stands. Damage found nearby is said first,
        # since it is the part worth a second look.
        kind = "uncertain"
        where = (f"damaged about here at {hms(d['donor_secs'])}: {nearby}" if nearby
                 else f"clean about here at {hms(d['donor_secs'])} by this detector")
        row["donor"] = (f"{name} {where} (offset {d['offset']:+.3f} s)"
                        + "; the frame could not be pinned by picture, so the frames examined may not be "
                          "the event's -- the recapture stands until they are checked by eye")
        banner, note = row["action"], (f"DV only; {name} is {'damaged about here' if nearby else 'clean about here'}, "
                                       f"but its frames could not be pinned by picture, so whether the tape "
                                       f"carries it is unsettled")
        heading = ("DONOR DAMAGED NEAR THE MOMENT, FRAMES NOT PINNED" if nearby
                   else "DONOR CLEAN NEAR THE MOMENT, FRAMES NOT PINNED")
    else:
        row["donor"] = (f"{name} clean on the event's frame(s) at {hms(d['donor_secs'])} (offset {d['offset']:+.3f} s)"
                        + (f", damaged nearby: {nearby}" if nearby else "") + pin)
        banner, note = row["action"], f"DV only, on the top line; {name} is clean on this frame"
        heading = "DONOR CLEAN ON THE EVENT'S FRAMES BY THIS DETECTOR"
    return kind, banner, note, heading


def tape_donors(root: str, tape: str, rows: list[dict]) -> list[str]:
    """The other captures of a tape its folder was built with: the paths
    recorded in coverage.json, or, for a folder built before they were
    recorded, the names the findings' donor column mentions."""
    try:
        with open(os.path.join(root, tape, "coverage.json"), encoding="utf-8") as fh:
            c = json.load(fh)
        if "donors" in c:
            return list(c["donors"])
    except (OSError, ValueError):
        pass
    names: list[str] = []
    for r in rows:
        d = r.get("donor") or ""
        m = re.match(r"(\S+) (?:clean at|clean on|looks clean|damaged too at|damaged on)", d) \
            or re.match(r"moment not found in (.+)", d)
        for name in (m.group(1).split(", ") if m else []):
            if name not in names:
                names.append(name)
    return names


def write_recapture_plan(root: str, rows: list[dict], decisions: dict[str, Decision] | None = None) -> str:
    """RECAPTURE_PLAN.md at the root: the RECAPTURE findings tape by tape in
    tape order, since a recapture is one playback of a tape and its moments
    are checked together, not by severity across tapes as in
    REVIEW_PLAN.md. Each moment says what is left if the recapture is
    damaged there too, and each tape names its capture file, the other
    captures of it (donors), its linked stills and what else a recapture
    would cover. `decisions` are the marks from both plans
    (shared_decisions)."""
    by_tape: dict[str, list[dict]] = {}
    for r in rows:
        by_tape.setdefault(r["tape"], []).append(r)
    out = ["# Recaptures, tape by tape", "",
           "A recapture is one playback of a tape, so its moments are listed here per",
           "tape in tape order rather than by severity across tapes as in REVIEW_PLAN.md.",
           "Each tape names the other captures of it that exist (its donors): a DV-only",
           "moment a donor is clean at is a splice from it, not a recapture (SPLICE in",
           "REVIEW_PLAN.md Step 1, counted under the tape here), and one the donor is",
           "damaged at on the same frame is treated as the tape's -- two playbacks",
           "agree, so a third is unlikely to differ -- and goes to REPAIR or ACCEPT,",
           "counted under the tape here. Only moments with no donor, or a donor that",
           "could not be found there, remain recaptures. Each",
           "tape's RECAPTURE stills are linked together in `<tape>/recapture/` to be",
           "viewed in one go. Under each moment, \"repair if the recapture fails here\"",
           "says what is left if the recapture is damaged there too: a single-field",
           "fill (the field and rows are named) mends a one-field event of up to three",
           "frames in this capture; a whole-frame event has no field to fill and is an",
           "edit. Under each item, tick what it needs -- splice (where another capture",
           "holds the moment), recapture, repair or ignore, or undecided to bring it back next time -- and",
           "write on the note line why: what the stills showed, what you want done. The",
           "item's first line says what it proposes; ticking a box is the decision. Both survive regeneration. The",
           "same moments are Step 2 of [REVIEW_PLAN.md](REVIEW_PLAN.md), and a decision",
           "marked in either file is carried to the other when the plans are",
           "regenerated.", ""]
    def also(tape):
        parts = []
        n = sum(1 for r in by_tape[tape] if r["action"] == "splice")
        if n:
            parts.append(f"{n} splice candidate(s) another capture is clean at (a recapture would cover them too)")
        n = sum(1 for r in by_tape[tape] if "damaged on the same frame" in (r.get("donor") or ""))
        if n:
            parts.append(f"{n} moment(s) damaged on the same frame in both captures, treated as the tape's "
                         f"(REPAIR or ACCEPT in REVIEW_PLAN.md, not a recapture)")
        n = sum(1 for r in by_tape[tape] if r["action"] == "minor" and r["verdict"] == "DV only")
        if n:
            parts.append(f"{n} minor DV-only top-line event(s)")
        return "; ".join(parts)

    none = []
    for tape in sorted(by_tape):
        rec = sorted((r for r in by_tape[tape] if r["action"] == "recapture"), key=lambda r: r["dv_time"])
        if not rec:
            none.append(tape)
            continue
        dv = ""
        try:
            with open(os.path.join(root, tape, "verdicts.json"), encoding="utf-8") as fh:
                dv = json.load(fh).get("dv", "")
        except (OSError, ValueError):
            pass
        when = (f"{len(rec)} moments, {rec[0]['dv_time'][:8]} to {rec[-1]['dv_time'][:8]}" if len(rec) > 1
                else f"1 moment, at {rec[0]['dv_time'][:8]}")
        out += [f"## {short_tape(tape)}  -- {when}", ""]
        if dv:
            out.append(f"capture: `{dv}`")
        donors = tape_donors(root, tape, by_tape[tape])
        out.append("donors:  " + (", ".join(f"`{d}`" for d in donors) if donors
                                  else "none -- no other capture of this tape"))
        out += [f"stills:  [{tape}/recapture/]({tape}/recapture/)", ""]
        for r in rec:
            details = [repair_if_recapture_fails(r)]
            details.append(f"donor: {r['donor']}" if r.get("donor") else
                           ("donor: not checked" if donors else "donor: none"))
            out.append(plan_item(r, details, tape=False))
        if also(tape):
            out += ["", "Also on this tape: " + also(tape) + "."]
        out.append("")
    if none:
        out += [NOTHING_TO_RECAPTURE, ""]
        for t in none:
            donors = tape_donors(root, t, by_tape[t])
            parts = [also(t)] if also(t) else []
            parts.append("donors: " + (", ".join(f"`{d}`" for d in donors) if donors else "none"))
            out.append(f"- {short_tape(t)}: " + "; ".join(parts))
        out.append("")
    out += confirmed_section(confirmed_for_plan(root, rows)[1], ("recapture", "splice"))
    out += ["Regenerated, with REVIEW_PLAN.md, by:", ""]
    out += run_in_repo(f"{TOOL} --root {shlex.quote(root)} --write-plans") + [""]
    path = os.path.join(root, "RECAPTURE_PLAN.md")
    write_decided(path, out, decisions)
    return path


class AlignmentWork(NamedTuple):
    """What the alignment of this tree still needs: proposals waiting in a
    review folder to be blinked, points sitting in a working alignment with
    no blink behind them, and proposals already blinked in a walk whose
    saves wait to be installed -- three different jobs."""
    proposed: int
    legacy: int
    installable: int = 0

    @property
    def total(self) -> int:
        """The points still to blink."""
        return self.proposed + self.legacy


def archive_alignment_for(root: str, update: str) -> str:
    """The read-only archive alignment a working alignment was copied from.

    The pair's review manifest records it. Without one -- a working file the
    older tooling left -- it is found by the tape folders' verdicts.json
    naming the archive they were judged against."""
    pair = os.path.basename(update).removesuffix(".alignment.json")
    # The pending review first, then the receipts of installed ones, newest
    # first: a fully reviewed pair has no review folder left beside it.
    receipts = sorted(glob.glob(os.path.join(glob.escape(os.path.dirname(os.path.abspath(update))),
                                             "installed", f"{glob.escape(pair)}.*.review")), reverse=True)
    for review in [review_dir_for(update)] + receipts:
        manifest = os.path.join(review, "manifest.json")
        if not os.path.isfile(manifest):
            continue
        try:
            with open(manifest, encoding="utf-8") as fh:
                archive = json.load(fh).get("archive_alignment", "")
            if os.path.isfile(archive):
                return archive
        except (OSError, ValueError, TypeError, AttributeError):
            pass
    for verdicts_path in glob.glob(os.path.join(root, "*", "verdicts.json")):
        try:
            with open(verdicts_path, encoding="utf-8") as fh:
                verdicts = json.load(fh)
        except (OSError, ValueError, TypeError):
            continue
        if not isinstance(verdicts, dict):
            continue
        # The build records the archive it started from; "alignment" is the
        # file it judged against, the archive itself only when the tree had
        # no working file for the pair yet (null for a tape with no DVD).
        for field in ("archive_alignment", "alignment"):
            archive = str(verdicts.get(field) or "")
            if os.path.isfile(archive) and pair_name(archive) == pair \
                    and os.path.dirname(os.path.abspath(archive)) != os.path.dirname(os.path.abspath(update)):
                return archive
    return ""


def blink_verified(point: dict) -> bool:
    """Whether a working alignment's point was measured or confirmed by a
    blink -- the only way this tree's alignments change."""
    return str(point.get("saved_by", "")).startswith("blink_compare.sh") or bool(point.get("blink_confirmed_at"))


def blinked_at(point: dict, working_points: list[dict]) -> bool:
    """Whether a blink has measured or confirmed the alignment at a proposed
    point's moment: a blink placed there saves at the point's own left-file
    time (within POINT_NEAR)."""
    try:
        secs = float(point["secs"])
    except (KeyError, TypeError, ValueError):
        return False
    return any(blink_verified(p) and abs(float(p.get("secs", -1e9)) - secs) < POINT_NEAR for p in working_points)


PROPOSAL_REACH = 10.0            # seconds: a blink reading this close, no break between, answers a proposal
SURVEY_MINUTES = 3.0             # a tape's alignment survey: no stretch longer than this without a blink
STEEP = 0.02                     # offset change per second of DV (0.6 frame/s) that only a break or splice makes


def alignment_steps(model: dict, sign: int) -> list[tuple[float, float]]:
    """The DV spans where a model's offset changes faster than tape drift
    can: between the two anchors of a recording break or a splice, where
    the offset steps. A blink reaching into one shows two scenes."""
    points = cls.dv_timeline_points(model, sign)
    return [(a, b) for (a, oa), (b, ob) in zip(points, points[1:])
            if b - a <= 1e-9 or abs(ob - oa) / (b - a) > STEEP]


def proposal_breaks(root: str, tape: str, fps: float, working: dict) -> list[tuple[float, float]]:
    """What a blink reading may not reach across to answer a proposal: the
    recording breaks the DVD comparison found, and the steps the working
    alignment already has -- on the far side of either the offset is the
    other scene's. A step runs between the points either side of a break,
    which can lie seconds beyond it; where a recorded break lies within a
    step, the break is where the scenes change, and the rest of the step is
    the same scene as the point that ends it."""
    breaks = recorded_breaks(root, tape, fps) if tape else []
    steps = [(a, b) for a, b in alignment_steps(working, alignment_sign(working))
             if not any(a <= c and d <= b for c, d in breaks)]
    return breaks + steps


def recorded_breaks(root: str, tape: str, fps: float) -> list[tuple[float, float]]:
    """The DV spans of the recording breaks and signal losses the DVD
    comparison found on a tape -- from the last good frame before to the
    first good one after, where the DV has flat frames between -- whether
    or not the alignment steps there."""
    try:
        with open(os.path.join(root, tape, "verdicts.json"), encoding="utf-8") as fh:
            results = json.load(fh).get("results") or []
    except (OSError, ValueError):
        return []
    return cls.break_spans(results, fps)


def marked_moments(root: str, marker: str) -> dict[str, list[float]]:
    """The DV moments of each tape whose blink, in any walk or run under
    blinks/, holds `marker`: blank.json (no picture there) or still.json
    (too little movement to judge)."""
    out: dict[str, list[float]] = {}
    for tsv in glob.glob(os.path.join(glob.escape(os.path.join(root, BLINKS_DIR)), "*", "regions.tsv")):
        try:
            with open(tsv, encoding="utf-8") as fh:
                rows = list(csv.DictReader(fh, delimiter="\t"))
        except OSError:
            continue
        for row in rows:
            if row.get("blink") and os.path.isfile(os.path.join(os.path.dirname(tsv), row["blink"], marker)):
                try:
                    out.setdefault(row["tape"], []).append(float(row["dv_secs"]))
                except (KeyError, ValueError):
                    pass
    return out


def latest_pending_saves(root: str) -> list[tuple[str, dict]]:
    """(path, save) of each blink folder's latest walk save waiting to be
    installed. A folder is one blink, and installing keeps only its latest
    save (by the time it was saved), so an earlier one never becomes a
    reading and must not be counted as one."""
    latest: dict[str, tuple[str, dict]] = {}
    for path in sorted(glob.glob(os.path.join(glob.escape(os.path.join(root, BLINKS_DIR)), "*", "*",
                                              "pending_offset_*.json"))):
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            continue
        if not isinstance(data, dict):
            continue
        folder = os.path.dirname(path)
        if folder not in latest or str(data.get("aligned_at") or "") > str(latest[folder][1].get("aligned_at") or ""):
            latest[folder] = (path, data)
    return sorted(latest.values())


def pending_readings(root: str, left_file: str, right_file: str) -> list[tuple[float, float]]:
    """(left-file time, offset) of the walk saves for a pair (its two files)
    that wait in the tree's blink folders to be installed: each folder's
    latest (latest_pending_saves), as installing keeps it."""
    out = []
    for _, data in latest_pending_saves(root):
        try:
            if (data.get("left_file"), data.get("right_file")) == (left_file, right_file):
                out.append((float(data["aligned_at_secs"]), float(data["offset"])))
        except (KeyError, TypeError, ValueError):
            continue
    return out


def alignment_sign(alignment: dict) -> int:
    """+1 when the DVD is the alignment's left file (DV time = left - offset),
    -1 when the DV is."""
    return -1 if str(alignment.get("left_file", "")).lower().endswith((".dv", ".dif")) else 1


def answered(dv: float, readings: list[float], breaks: list[tuple[float, float]],
             reach: float = PROPOSAL_REACH) -> bool:
    """Whether a blink reading (a DV moment) within `reach` of `dv`, with no
    break between the two, has measured the alignment there."""
    for t in readings:
        lo, hi = min(t, dv), max(t, dv)
        if hi - lo <= reach and not any(a < hi and b > lo for a, b in breaks):
            return True
    return False


class Proposals(NamedTuple):
    """A pair's proposed points by what they still need."""
    open: list[dict]             # still to blink, each with its DV moment ("dv") and record
    installable: list[dict]      # answered by a walk's save that waits to be installed
    blank: list[dict]            # no picture to align -- a blink found none, or a recording break: nothing to blink


def open_proposals(root: str, update: str) -> Proposals:
    """A pair's proposed points (its review folder's manifest), each placed
    by what the blinks say. A proposal is answered by a blink reading within
    PROPOSAL_REACH of it with no recording break or alignment step between
    (proposal_breaks) -- the alignment
    there is measured, whatever moment the blink was made at -- installed
    (settled) or waiting in a walk's folder (to install); one a blink
    replaced (declined) is settled too. One where a blink found no picture
    is set aside, as is one inside a recording break the DVD comparison
    recorded, where the DV has no picture to align. The rest are open:
    blink_align.py --proposals blinks exactly these, and the plan counts
    exactly these."""
    empty = Proposals([], [], [])
    manifest_path = os.path.join(review_dir_for(update), "manifest.json")
    try:
        with open(manifest_path, encoding="utf-8") as fh:
            manifest = json.load(fh)
        records = manifest.get("points") or []
        fps = float(manifest.get("dv_fps") or 30000 / 1001)
    except (OSError, ValueError, TypeError, AttributeError):
        return empty
    try:
        with open(update, encoding="utf-8") as fh:
            working = json.load(fh)
    except (OSError, ValueError, TypeError):
        working = {}
    accepted = working.get("offset_points") or []
    sign = alignment_sign(working)
    tape = tape_of(str(manifest.get("dv") or "")) if manifest.get("dv") else ""
    breaks = proposal_breaks(root, tape, fps, working)
    blanks = marked_moments(root, "blank.json").get(tape, []) if tape else []
    # Inside a recording break the DV has no picture: the frames there match
    # the DVD's at any offset, so a point proposed there measures nothing.
    no_picture = recorded_breaks(root, tape, fps) if tape else []

    def dv_of(secs: float, offset: float) -> float:
        return secs - offset if sign > 0 else secs
    installed = [dv_of(float(p["secs"]), float(p["offset"])) for p in accepted
                 if blink_verified(p) and "secs" in p and "offset" in p]
    pending = [dv_of(s, o) for s, o in pending_readings(root, str(working.get("left_file", "")),
                                                        str(working.get("right_file", "")))]
    turned_down = declined_points(update)
    out = Proposals([], [], [])
    for record in records:
        p = record.get("point", record) if isinstance(record, dict) else {}
        try:
            dv = dv_of(float(p["secs"]), float(p["offset"]))
        except (KeyError, TypeError, ValueError):
            continue
        if blinked_at(p, accepted) or answered(dv, installed, breaks) \
                or any(cls.same_moment(p, d, fps) for d in turned_down):
            continue
        item = dict(record, dv=dv, tape=tape)
        if answered(dv, pending, breaks):
            out.installable.append(item)
        elif any(abs(dv - t) <= 1.0 for t in blanks) or any(a < dv < b for a, b in no_picture):
            out.blank.append(item)
        else:
            out.open.append(item)
    return out


def undecided_proposals(root: str, update: str) -> int:
    """How many of a pair's proposed points are still to blink
    (open_proposals)."""
    return len(open_proposals(root, update).open)


def proposal_stretches(root: str) -> dict[str, list[tuple[float, float]]]:
    """By tape, the DV stretch each alignment point waiting to be blinked
    (open_proposals) can change: a point added to the drift model moves it
    from the point before to the point after, and the judge measures again
    every event within REUSE_REACH of a change."""
    out: dict[str, list[tuple[float, float]]] = {}
    for update in glob.glob(os.path.join(root, ALIGNMENT_DIR, "*.alignment.json")):
        proposals = open_proposals(root, update).open
        if not proposals:
            continue
        try:
            with open(update, encoding="utf-8") as fh:
                working = json.load(fh)
        except (OSError, ValueError):
            working = {}
        sign = alignment_sign(working)
        points = sorted(float(p["secs"]) - float(p["offset"]) if sign > 0 else float(p["secs"])
                        for p in working.get("offset_points") or [] if "secs" in p and "offset" in p)
        for p in proposals:
            if not p.get("tape") or p.get("dv") is None:
                continue
            t = float(p["dv"])
            before = [x for x in points if x < t]
            after = [x for x in points if x > t]
            out.setdefault(p["tape"], []).append(((before[-1] if before else 0.0) - cls.REUSE_REACH,
                                                  (after[0] if after else float("inf")) + cls.REUSE_REACH))
    return out


def pending_alignment_points(root: str) -> AlignmentWork:
    """What the tree's alignments still need, over every pair.

    Counted separately because each is a different command: proposals
    waiting in a pair's review folder (blink_align.py --proposals), points
    sitting in a working alignment with no blink behind them (--points) --
    which the build guard refuses to use -- and proposals blinked in a walk
    whose saves are not installed yet (--install)."""
    proposed = legacy = installable = 0
    for update in glob.glob(os.path.join(root, ALIGNMENT_DIR, "*.alignment.json")):
        proposals = open_proposals(root, update)
        proposed += len(proposals.open)
        installable += len(proposals.installable)
        archive = archive_alignment_for(root, update)
        if archive:
            legacy += len(unreviewed_points(update, archive))
    return AlignmentWork(proposed, legacy, installable)


def record_alignment_used(verdicts_path: str, archive: str) -> None:
    """Keep in verdicts.json the read-only archive the pair's alignment
    started from. The classifier records the model it judged with
    (alignment_points_judged) itself."""
    with open(verdicts_path, encoding="utf-8") as fh:
        verdicts = json.load(fh)
    verdicts["archive_alignment"] = os.path.abspath(archive)
    with open(verdicts_path, "w", encoding="utf-8") as fh:
        json.dump(verdicts, fh, indent=2)
        fh.write("\n")


def _points_of(path: str) -> list[dict]:
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh).get("offset_points") or []
    except (OSError, ValueError, TypeError, AttributeError):
        return []


def accepted_alignment_changes(root: str) -> list[tuple[str, str, str]]:
    """(pair, working alignment, archive alignment) for every pair whose
    working alignment holds accepted points its archive does not, or records
    other sizes for its files -- those a blink last measured it on, which a
    player checks before it uses the archive's copy beside the media
    (lib/alignment_sidecar.py): a model --copy-alignments has not yet copied
    back."""
    changed = []
    for working in sorted(glob.glob(os.path.join(root, ALIGNMENT_DIR, "*.alignment.json"))):
        archive = archive_alignment_for(root, working)
        if not archive:
            continue
        old_points = _points_of(archive)
        if any(p.get("reviewed_at") and not any(same_alignment_point(p, q) for q in old_points)
               for p in _points_of(working)) or _sizes_of(working) - _sizes_of(archive):
            changed.append((os.path.basename(working).removesuffix(".alignment.json"), working, archive))
    return changed


def _sizes_of(path: str) -> set[tuple[str, int]]:
    """The file sizes an alignment records."""
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return set()
    return {(k, data[k]) for k in ("left_file_size", "right_file_size")
            if isinstance(data, dict) and isinstance(data.get(k), int)}


def ask_yes_no(question: str) -> bool:
    """y or n: anything else, a bare Enter included, asks again. Keys typed
    before the question appeared are discarded; closed input answers no."""
    if sys.stdin.isatty():
        with contextlib.suppress(ImportError, OSError):
            import termios
            termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
    while True:
        print(f"{question} [y/n] ", end="", flush=True)
        line = sys.stdin.readline()
        if not line:
            print(flush=True)
            return False
        answer = line.strip().lower()
        if answer in ("y", "n"):
            return answer == "y"
        print("Answer y or n.", flush=True)


def _read_bytes(path: str) -> bytes:
    with open(path, "rb") as fh:
        return fh.read()


def _backup_name(path: str, stamp: str) -> str:
    """A name beside PATH for its backup that no file has yet."""
    candidate, n = f"{path}.bak-{stamp}", 1
    while os.path.lexists(candidate):
        n += 1
        candidate = f"{path}.bak-{stamp}-{n}"
    return candidate


def _replace_from(data: bytes, target: str) -> None:
    """TARGET holds DATA: written beside it and renamed over it, keeping
    its permissions, so a reader sees the old file or the new one whole."""
    mode = stat.S_IMODE(os.stat(target).st_mode)
    fd, temp = tempfile.mkstemp(prefix=".alignment.", dir=os.path.dirname(os.path.abspath(target)))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(temp, mode)
        os.replace(temp, target)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temp)
        raise


def copy_alignments(root: str, assume_yes: bool) -> int:
    """Copy each corrected working alignment over the alignment kept beside
    its DVD (<pair>.annotations/alignment.json), the copy the players and
    chapter seeding start from.

    The pairs are those the plan names (accepted_alignment_changes). Every
    one is checked before anything is written, and nothing is copied when
    any fails: a working alignment holding a point no blink passed is not
    the one a build would use (alignment_to_build_against), and an archive
    copy holding a point the working alignment lacks, which no blink
    replaced, has changed since the tree took it -- copying over it would
    lose that point. The files are read again after the question, so one
    that changed while it was asked is not copied either. Each archive copy
    is kept beside itself as <name>.bak-<time> before it is replaced."""
    root = os.path.abspath(root)
    changed = accepted_alignment_changes(root)
    if not changed:
        print("Nothing to copy: every working alignment matches the copy beside its DVD.")
        return 0
    problems, plans = [], []
    for pair, working, archive in changed:
        try:
            use, pending = alignment_to_build_against(root, archive)
        except ValueError as exc:
            problems.append(f"{pair}: {exc}")
            continue
        if pending or os.path.realpath(use) != os.path.realpath(working):
            problems.append(f"{pair}: {len(pending)} point(s) in {working} have no blink behind them; blink "
                            f"them first: {BLINK} --root {shlex.quote(root)} --points --walk")
            continue
        new, old = _points_of(working), _points_of(archive)
        replaced = declined_points(working)
        lost = [p for p in old if not any(same_alignment_point(p, q) for q in new)
                and not any(same_alignment_point(p, d) for d in replaced)]
        if lost:
            problems.append(f"{pair}: {archive} holds {len(lost)} point(s) the working alignment lacks and no "
                            f"blink replaced (the first at {float(lost[0].get('secs', 0)):.3f} s): it changed "
                            f"after the findings tree took it, and copying would lose them")
            continue
        added = [p for p in new if not any(same_alignment_point(p, q) for q in old)]
        dropped = [p for p in old if not any(same_alignment_point(p, q) for q in new)]
        plans.append((pair, working, archive, _read_bytes(working), _read_bytes(archive),
                      len(old), len(new), len(added), len(dropped),
                      bool(_sizes_of(working) - _sizes_of(archive))))
    for pair, working, archive, _, _, before, after, added, dropped, sizes in plans:
        print(f"{pair}\n    {archive}\n    {before} -> {after} point(s): {added} added, {dropped} replaced "
              f"by a blink" + ("; the file sizes it describes updated" if sizes else ""))
    if problems:
        print(f"[ERROR] Nothing copied; {len(problems)} pair(s) need attention first:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    if not assume_yes and not ask_yes_no(f"Copy {len(plans)} working alignment(s) over the copies beside "
                                         f"their DVDs, keeping each old copy as a backup?"):
        print("Nothing copied.")
        return 0
    stale = [pair for pair, working, archive, w_bytes, a_bytes, *_ in plans
             if not (os.path.isfile(working) and os.path.isfile(archive)
                     and _read_bytes(working) == w_bytes and _read_bytes(archive) == a_bytes)]
    if stale:
        print(f"[ERROR] Nothing copied: {', '.join(stale)} changed while the question was open; run this "
              f"again.", file=sys.stderr)
        return 1
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    for done, (pair, working, archive, w_bytes, a_bytes, *_) in enumerate(plans):
        try:
            backup = _backup_name(archive, stamp)
            with open(backup, "xb") as fh:
                fh.write(a_bytes)
            shutil.copystat(archive, backup)
            _replace_from(w_bytes, archive)
            if _read_bytes(archive) != w_bytes:
                raise OSError(errno.EIO, "what was written does not read back the same")
        except OSError as exc:
            print(f"[ERROR] {archive}: {exc}", file=sys.stderr)
            if exc.errno in (errno.EROFS, errno.EACCES, errno.EPERM):
                print("        The folder cannot be written. If the drive holding the DVDs is mounted "
                      "read-only, remount it read-write, run this again, and remount it read-only after.",
                      file=sys.stderr)
            print(f"        {done} of {len(plans)} copied before this one; it and the rest were not.",
                  file=sys.stderr)
            return 1
        print(f"copied: {archive} (the previous copy kept as {os.path.basename(backup)})")
    print(f"Copied {len(plans)} alignment(s).")
    return 0


ON_THE_MODEL = 1e-9    # seconds: a point this close to the model is a knot on it, floating-point noise aside


def judged_points(verdicts: dict, verdicts_path: str) -> list[dict]:
    """The model a tape folder's verdicts were judged with: the alignment
    file's points and the break anchors the classifier added in that run.

    The classifier records it. A folder built before it did is judged by
    the file it names -- a read-only archive still holds what it held, and a
    point in a working file reviewed after the folder was built is one the
    build did not have -- plus the break anchors its verdicts list."""
    if verdicts.get("alignment_points_judged") is not None:
        return verdicts["alignment_points_judged"]
    used = verdicts.get("alignment_points_used")
    if used is None:
        built_at = datetime.fromtimestamp(os.path.getmtime(verdicts_path), timezone.utc)
        used = [p for p in _points_of(str(verdicts.get("alignment") or ""))
                if not str(p.get("reviewed_at", "")) > built_at.strftime("%Y-%m-%dT%H:%M:%SZ")]
    anchors = [r["point"] for r in verdicts.get("alignment_points_added") or []
               if r.get("which") in ("before", "after") and isinstance(r.get("point"), dict)]
    return list(used) + [a for a in anchors if not any(same_alignment_point(a, u) for u in used)]


def tapes_due_rebuild(root: str) -> list[tuple[str, int]]:
    """(tape, changes) for every tape folder whose verdicts were judged with
    a model its next build would not use: a point accepted since, which the
    build lacked, or a point it used that has since been declined (a break
    anchor the classifier measured, or a point its own blink check replaced);
    or whose "on DVD" verdicts rest on a DVD match at a declined offset; or
    with a misaligned finding a blink has since checked.
    A break anchor still waiting for review is not a change: the next build
    measures it again and uses it the same way, and neither is a new point
    lying on the judged model (a blink saved at nudge 0 is stored there): a
    knot on a straight segment leaves the model exactly as it was. Any other
    change counts, however small -- the classifier rounds mapped times to
    frames, so a fraction of a frame can still move a window by one."""
    due = []
    for verdicts_path in sorted(glob.glob(os.path.join(root, "*", "verdicts.json"))):
        tape = os.path.basename(os.path.dirname(verdicts_path))
        if tape.endswith((".building", ".previous")):
            continue
        try:
            with open(verdicts_path, encoding="utf-8") as fh:
                verdicts = json.load(fh)
            built_with = str(verdicts.get("alignment") or "")      # "" for a tape with no DVD
        except (OSError, ValueError, TypeError, AttributeError):
            continue
        if not built_with:
            continue
        archive = str(verdicts.get("archive_alignment") or built_with)
        updates = os.path.join(os.path.abspath(root), ALIGNMENT_DIR)
        if os.path.dirname(os.path.abspath(archive)) == updates:
            archive = archive_alignment_for(root, archive)
            if not archive:
                continue
        if not os.path.isfile(archive):
            continue
        fps = float(verdicts.get("dv_fps") or 30000 / 1001)
        try:
            with open(alignment_to_build_against(root, archive)[0], encoding="utf-8") as fh:
                upcoming = json.load(fh)
        except (OSError, ValueError, TypeError):
            continue
        next_points = upcoming.get("offset_points") or []
        used = judged_points(verdicts, verdicts_path)
        turned_down = declined_points(os.path.join(updates, f"{pair_name(archive)}.alignment.json"))
        sign = -1 if str(upcoming.get("left_file", "")).lower().endswith((".dv", ".dif")) else 1
        judged_model = {"offset": upcoming.get("offset", 0.0), "offset_points": used}

        def moves_model(p: dict) -> bool:
            try:
                secs, offset = float(p["secs"]), float(p["offset"])
            except (KeyError, TypeError, ValueError):
                return True
            dv = secs - offset if sign > 0 else secs
            return abs(offset - cls.offset_for_dv(judged_model, sign, dv)) > ON_THE_MODEL

        added = [p for p in next_points if not any(same_alignment_point(p, u) for u in used)
                 and moves_model(p)]
        dropped = [u for u in used if not any(same_alignment_point(u, p) for p in next_points)
                   and any(cls.same_moment(u, d, fps) for d in turned_down)]
        # A verdict resting on a DVD match at an offset since declined is
        # judged inconclusive by the next build.
        unfounded = [r for r in verdicts.get("results") or []
                     if r.get("verdict") == "on DVD"
                     and cls.match_was_declined(r.get("match") or {}, float(r.get("dv_secs", 0)),
                                                float(r.get("dvd_secs", 0)), sign, fps, turned_down)]
        # A finding left misaligned -- the comparison could not tell it was
        # looking at the same moment -- that a blink has since checked is
        # judged again: the blink settles the alignment even where it moved
        # nothing (judge_dropouts.blink_checked).
        breaks = cls.break_spans(verdicts.get("results") or [], fps)
        rechecked = [r for r in verdicts.get("results") or []
                     if r.get("verdict") == "misaligned"
                     and cls.blink_checked(upcoming, sign, float(r.get("dv_secs", 0)), fps, breaks)]
        if added or dropped or unfounded or rechecked:
            due.append((tape, len(added) + len(dropped) + len(unfounded) + len(rechecked)))
    return due


def add_to_note(note: str, text: str) -> str:
    """`text`, a sentence of its own, after the reviewer's `note`: a note
    typed without a closing full stop gets one, so the two read as two
    sentences."""
    note = note.strip()
    if not note:
        return text
    return f"{note}{'' if note[-1] in '.!?' else '.'} {text}"
DECISION_MARKS = ("splice", "recapture", "repair", "ignore")     # what decides an item; misaligned alone does not
# The fill a repair would make (preview_repairs.py): a line or field event
# on named rows of one field, up to REPAIR_MAX_FRAMES frames, its damaged
# lines rebuilt from the neighbouring frames or from the other field's; and
# a band, spike or corrupt event (MEASURED_KINDS), which names no field, a
# line event as wide as a band (MEASURED_LINE_ROWS), and anything you marked
# by hand, the damaged field, rows and frames measured on the capture when it
# is previewed -- previewed for every finding not decided ignore and not in the
# overscan, in REPAIR_PREVIEWS beside the tree, with a verdict on each
# (FILL_VERDICTS: good enough from the neighbouring frames, good enough from
# the other field, needs a recapture or splice, can't tell, nothing to repair
# on the frame).
FILL_ACTIONS = ("splice", "recapture", "repair")
MEASURED_KINDS = ("band", "spike", "corrupt")
MEASURED_LINE_ROWS = 32         # a line event over this many rows is a band: its damage is measured too
FRAME_ROWS = 480                # a DV frame's rows: the whole frame, for an event that names none
FILL_BOTTOM_OVERSCAN = 464      # a fill wholly on the rows from here down is in the overscan at the bottom
FILL_VERDICTS = ("frames", "field", "needs", "unsure", "nothing")   # good from the neighbouring frames, the other field
REPAIR_PREVIEWS = "repair_previews"
PREVIEWS_LEFT_OUT = "left_out.tsv"     # in REPAIR_PREVIEWS: the findings its build left out, and why
LEFT_UNREAD = "frames could not be read"   # a why there: a finding chosen, its frames not decodable


def marked_by_hand(r: dict) -> bool:
    """Whether a finding is one you asked about: a mark of yours in a
    glitches.tsv with nothing detected on it, or a detected event a mark of
    yours fell on."""
    return r.get("type") == "mark" or "glitches.tsv" in (r.get("source") or "")


def field_fill(r: dict) -> tuple[dict | None, str]:
    """The fill a findings row could get -- {"field", "rows": (a, b),
    "frames", "measured", "marked"} -- or None and why not. A band, spike or corrupt
    event (MEASURED_KINDS), and a mark of yours with nothing detected on it,
    are measured: which field is damaged, and where, is found on the
    capture when it is previewed (field ""); without rows of its own, its
    rows are the whole frame. A line event over MEASURED_LINE_ROWS rows, or
    one a mark of yours fell on (marked_by_hand), is measured too, in its
    own field, the damage found added to its rows. A mark made on another
    capture and not found on this one (MARK_UNLOCATED) gets none: its time
    is the other capture's, and this one's moment is not known."""
    if r.get("type") == "mark" and MARK_UNLOCATED in (r.get("source") or ""):
        return None, "a mark made on another capture, not found on this one"
    marked = marked_by_hand(r)
    measured = r.get("type") in MEASURED_KINDS or r.get("type") == "mark"
    if not measured and (r.get("type") not in ("field", "line") or r.get("field") not in ("even", "odd")):
        return None, f"a {r.get('type') or 'finding'} with no one field damaged"
    try:
        rows = str(r.get("rows") or "")
        a, b = (int(x) for x in rows.split("-", 1)) if rows or not measured else (0, FRAME_ROWS - 1)
        n = int(r.get("frames") or 1)
    except ValueError:
        return None, "its rows or frames cannot be read"
    if n > cls.REPAIR_MAX_FRAMES:
        return None, f"{n} frames: a fill mends up to {cls.REPAIR_MAX_FRAMES}"
    if not 0 <= a <= b:
        return None, "its rows or frames cannot be read"
    wide = not measured and (b - a + 1 >= MEASURED_LINE_ROWS or marked)
    return {"field": "" if measured else r["field"], "rows": (a, b), "frames": n, "measured": measured or wide,
            "marked": marked}, ""


def fill_overscan(rows: tuple[int, int]) -> str:
    """"top" or "bottom" for a fill on rows a television does not show, else ""."""
    if cls.in_overscan({"rows": rows}):
        return "top"
    return "bottom" if rows[0] >= FILL_BOTTOM_OVERSCAN else ""


def fill_candidates(rows: list[dict], decisions: dict[str, Decision]) -> tuple[list[tuple[dict, dict, tuple]],
                                                                               list[tuple[dict, str, tuple]]]:
    """The findings a fill could mend, to preview: each (row, its fill
    (field_fill), its decision's marks) not decided ignore -- decided splice,
    recapture or repair, or with nothing decided proposing one, or marked by
    you (marked_by_hand), whatever it proposes -- and not in the overscan,
    unless marked by you, its frame measured, or decided repair: you saw
    damage there, which may reach rows a television shows; and those left
    out, each (row, why, its decision's marks): in the overscan, or decided
    repair with no fill to give."""
    out, left = [], []
    for r in rows:
        marks = (decisions.get(item_key(r)) or Decision((), "")).marks
        if "ignore" in marks:
            continue
        fill, why = field_fill(r)
        if fill is None:
            if "repair" in marks:
                left.append((r, f"no fill: {why}", marks))
            continue
        if not (fill["marked"] or any(m in FILL_ACTIONS for m in marks)
                or (not any(m in DECISION_MARKS for m in marks) and r.get("action") in FILL_ACTIONS)):
            continue
        where = fill_overscan(fill["rows"])
        if where and not fill["marked"] and "repair" not in marks:
            left.append((r, f"overscan at the {where}", marks))
            continue
        out.append((r, fill, marks))
    return out, left


def _previews_table(root: str, name: str) -> list[dict]:
    path = os.path.join(os.path.dirname(os.path.abspath(root)), REPAIR_PREVIEWS, name)
    try:
        with open(path, encoding="utf-8") as fh:
            return list(csv.DictReader(fh, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\"))
    except OSError:
        return []


def previews_looked_at(root: str) -> set[str]:
    """The findings the repair previews beside the tree have a verdict for,
    by item key -- on every frame it would repair (a preview item each,
    "finding" its key), each given on the fill the preview shows now (its
    fill_id in the previews' items.json), drawn from the capture its tape
    has now (its capture_digest there): a verdict on another fill, or on the
    pictures of another capture, is not this one's, and the previews are to
    be built again."""
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(root)), REPAIR_PREVIEWS, "items.json"),
                  encoding="utf-8") as fh:
            items = json.load(fh)
        parts: dict[str, list[dict]] = {}
        for i in items:
            parts.setdefault(i.get("finding", i["key"]), []).append(i)
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return set()
    reviews = {r["key"]: r for r in _previews_table(root, "reviews.tsv")}
    now: dict[str, str] = {}

    def capture_now(tape: str) -> str:
        if tape not in now:
            now[tape] = capture_digest(tape_capture(root, tape)) if tape else ""
        return now[tape]

    def looked(i: dict) -> bool:
        r = reviews.get(i["key"]) or {}
        return (r.get("verdict") in FILL_VERDICTS and r.get("fill") == i.get("fill_id", "")
                and i.get("capture", "") == capture_now(i.get("tape", "")))
    return {key for key, frames in parts.items() if all(looked(i) for i in frames)}


def tape_capture(root: str, tape: str) -> str:
    """The DV capture a tape's findings were made on (its events.json)."""
    for where in (os.path.join(root, tape), os.path.join(root, tape + ".previous")):
        try:
            with open(os.path.join(where, "events.json"), encoding="utf-8") as fh:
                return json.load(fh).get("input") or ""
        except (OSError, ValueError, AttributeError):
            continue
    return ""


def capture_identity(path: str) -> str:
    """A capture file as a left-out preview records it (judge_dropouts
    media_id: path, inode, size, modification and change times), or "" when
    it cannot be read."""
    try:
        return json.dumps(cls.media_id(path))
    except OSError:
        return ""


def capture_digest(path: str) -> str:
    """capture_identity in short -- what a repair preview records of the
    capture it was drawn from, in its items and fill ids -- or "" when it
    cannot be read."""
    ident = capture_identity(path)
    return hashlib.sha1(ident.encode()).hexdigest()[:12] if ident else ""


def previews_left_out(root: str, rows: list[dict]) -> set[str]:
    """The findings the previews' last build could not draw -- their frames
    could not be read (PREVIEWS_LEFT_OUT) -- by item key, while what that
    rested on still holds: the finding (of `rows`) on the same frames, its
    tape's capture the same file. Nothing to look at, so nothing to wait
    for; a record that no longer holds is not honoured, and the previews are
    to be built again."""
    now = {item_key(r): r for r in rows}
    ids: dict[str, str] = {}
    held = set()
    for e in _previews_table(root, PREVIEWS_LEFT_OUT):
        if e.get("why") != LEFT_UNREAD:
            continue
        r = now.get(e.get("key", ""))
        if r is None or str(r.get("dv_frame")) != e.get("frame") or str(r.get("frames") or 1) != e.get("frames"):
            continue
        dv = e.get("dv") or ""
        if not dv or dv != tape_capture(root, r["tape"]):
            continue
        if dv not in ids:
            ids[dv] = capture_identity(dv)
        if ids[dv] and ids[dv] == e.get("dv_id"):
            held.add(e["key"])
    return held


def step_names(numbers: list[int]) -> str:
    """"step 2" or "steps 1, 3 and 4"."""
    if len(numbers) == 1:
        return f"step {numbers[0]}"
    return "steps " + ", ".join(map(str, numbers[:-1])) + f" and {numbers[-1]}"


def next_steps(root: str) -> list[str]:
    """The tree in a few lines and what to do next, in order: the checks
    the plan makes (alignment points to blink or install, tapes due a
    rebuild, items to decide, decided items to blink, a changed alignment
    to check and copy to the archive), each with the command that does it;
    printed when the plans are written. An item is decided by what is to
    be done about it -- splice, recapture, repair or ignore -- not by
    `misaligned`, which only says its alignment is in question."""
    aside: list[dict] = []
    rows = listed_rows(root, set_aside=aside)
    decisions = plan_decisions(os.path.join(root, "REVIEW_PLAN.md"))
    with_dvd = set()
    for tape in {r["tape"] for r in rows}:
        try:
            with open(os.path.join(root, tape, "verdicts.json"), encoding="utf-8") as fh:
                if json.load(fh).get("dvd"):
                    with_dvd.add(tape)
        except (OSError, ValueError, AttributeError):
            pass
    act = [r for r in rows if r["action"] in DECIDED_ACTIONS]
    undecided = [r for r in act
                 if not any(m in DECISION_MARKS for m in (decisions.get(item_key(r)) or Decision((), "")).marks)]
    tapes = {r["tape"] for r in rows}
    decided = len(act) - len(undecided)
    out = [f"Summary: {len(tapes)} tapes, {len(tapes & with_dvd)} of them with a DVD transfer to compare against. "
           f"{len(act)} findings propose an action; {decided} decided so far."]
    if aside:
        out += textwrap.wrap(gap_line(aside), 100, subsequent_indent="         ")
    # Every command is whole: the script by its full path, so it runs as
    # printed from any directory.
    q_root = shlex.quote(root)
    blink = f"{shlex.quote(os.path.join(REPO, BLINK))} --root {q_root}"
    gui = f"{shlex.quote(os.path.join(REPO, GUI))} --root {q_root}"
    example = shlex.quote(os.path.join(REPO, EXAMPLE))
    steps: list[list[str]] = []           # each: what to do, then its lines (commands start with "$ ")
    blinks: list[int] = []                # the step numbers that are blinks
    # The alignment first: where a tape has a DVD, its verdicts rest on it,
    # so a blink that corrects it changes what there is to decide. Waiting
    # saves are installed before anything is blinked against the alignment
    # they change. The archive copy comes last, once nothing can change it.
    work = pending_alignment_points(root)
    import blink_align                        # the blink tool's own counts of what its modes would do
    waiting = blink_align.saves_waiting(root)
    if waiting:
        steps.append([f"Install the {waiting} blink save(s) waiting in a walk's folder or the download folder",
                      f"$ {blink} --install"])
    # A tape's survey -- either side of each break, every SURVEY_MINUTES
    # between, its points and proposals, bisections of its jumps -- comes
    # first while any blink of it is missing: it holds the proposal and
    # point blinks too, so they are not steps of their own then.
    survey = blink_align.survey_to_blink(root)
    if survey:
        by_tape = ", ".join(f"{tape} {n}" for tape, n in sorted(survey.items()))
        steps.append([f"Survey the alignment: {sum(survey.values())} blink(s) on {len(survey)} tape(s) ({by_tape}) "
                      f"-- either side of each break, at most {SURVEY_MINUTES:g} minutes apart between, at each "
                      "point no blink has confirmed and each proposal, and where the offset jumps",
                      "Save Offset in each blink, nudged until the two rows match (at nudge 0 too).",
                      f"$ {blink} --survey --walk"])
        blinks.append(len(steps))
    if work.proposed and not survey:
        steps.append([f"Blink the {work.proposed} alignment point(s) the DVD comparison proposed",
                      "Save Offset in each blink, nudged until the two rows match (at nudge 0 too).",
                      f"$ {blink} --proposals --walk"])
        blinks.append(len(steps))
    if work.legacy and not survey:
        steps.append([f"Blink the {work.legacy} alignment point(s) no blink has checked yet",
                      "Save Offset in each blink, nudged until the two rows match (at nudge 0 too).",
                      f"$ {blink} --points --walk"])
        blinks.append(len(steps))
    misaligned = blink_align.misaligned_to_blink(root)
    if misaligned:
        steps.append([f"Blink the {misaligned} finding(s) the DVD comparison left misaligned -- it could not tell "
                      f"the DVD row is the same moment -- so they can be judged",
                      "Save Offset in each blink, nudged until the two rows match (at nudge 0 too); the rebuild "
                      "below then gives them a verdict.",
                      f"$ {blink} --misaligned --walk"])
        blinks.append(len(steps))
    changed = accepted_alignment_changes(root)
    if changed:
        regions = blink_align.changes_to_blink(root)
        if regions:
            steps.append([f"Blink the {regions} place(s) where the corrected alignment differs most from the "
                          f"archive's and no blink nearby has measured it",
                          f"$ {blink} --changes --walk"])
            blinks.append(len(steps))
    due = tapes_due_rebuild(root)
    if due:
        steps.append([f"Rebuild the {len(due)} tape(s) whose alignment the blinks corrected, so their findings "
                      f"are judged again (reuses the kept scans; a few minutes a tape)",
                      f"$ {example} " + " ".join(shlex.quote(t) for t, _ in due)])
    elif work.proposed or work.legacy or misaligned or survey:
        # Which tapes a blink corrects is known only once it is saved: the
        # plans written again name them, with the command that rebuilds them.
        steps.append(["Then write the plans again: they name the tapes those blinks corrected, and the command "
                      "that rebuilds them, so the findings near a corrected point are judged again before they "
                      "are decided (a few minutes a tape)",
                      f"$ {shlex.quote(os.path.abspath(__file__))} --root {q_root} --write-plans"])
    if undecided:
        by_action: dict[str, int] = {}
        for r in undecided:
            by_action[r["action"]] = by_action.get(r["action"], 0) + 1
        per_tape: dict[str, int] = {}
        for r in undecided:
            per_tape[r["tape"]] = per_tape.get(r["tape"], 0) + 1
        first = sorted(per_tape)[0]
        stretches = proposal_stretches(root) if work.proposed else {}
        near = [r for r in undecided
                if any(lo <= dd.parse_seek_seconds(r["dv_time"]) <= hi for lo, hi in stretches.get(r["tape"], ()))]
        steps.append([
            f"Decide the {len(undecided)} finding(s) still undecided ("
            + ", ".join(f"{by_action[a]} proposing {a}" for a in DECIDED_ACTIONS if by_action.get(a)) + ")",
            *([f"{len(near)} of them, on {len({r['tape'] for r in near})} tape(s), lie where an alignment point "
               f"still to blink can move the alignment -- between the points either side of it: a corrected point "
               f"can change what they propose, so decide those once their tapes are rebuilt -- one decided before "
               f"is kept, and shown under \"proposal changed since decided\" if it changes. The other "
               f"{len(undecided) - len(near)} can be decided now."]
              if near else []),
            f"Tape by tape, oldest first, is the easiest way through. The first, {short_tape(first)}, "
            f"has {per_tape[first]}:",
            f"$ {gui} --tape {shlex.quote(first)}",
            f"or every tape in one sitting ({len(per_tape)} tapes):",
            f"$ {gui}",
            "The browser shows each finding's still with its boxes beside it, always in the same order, "
            "the one the finding proposes marked (proposed). Click the box for what the moment needs -- splice (another capture is clean "
            "there), recapture, repair (fill the damaged field) or ignore -- and type why in the note. When "
            "you cannot tell whether the DV and DVD rows are the same moment, click \"blink this moment\": a "
            "blink comparison opens in the same tab, and its Save Offset corrects the alignment if needed and "
            "brings you back with the result. The arrow buttons at the top move between findings. Every "
            "click and note is saved into REVIEW_PLAN.md as you go (keyboard shortcuts, for speed: 1-9 the "
            "boxes, n the note, arrows or j/k to move, b to blink); Ctrl-C in the terminal stops "f"the GUI. What each proposal means: {os.path.join(root, 'REVIEW_PLAN.md')}."])
    fills, _ = fill_candidates(rows, decisions)
    looked, unread = previews_looked_at(root), previews_left_out(root, rows)
    unseen = [r for r, _, _ in fills if item_key(r) not in looked and item_key(r) not in unread]
    if unseen:
        tool = shlex.quote(os.path.join(REPO, PREVIEW))
        previews = shlex.quote(os.path.join(os.path.dirname(os.path.abspath(root)), REPAIR_PREVIEWS))
        skipped = sum(1 for r, _, _ in fills if item_key(r) in unread and item_key(r) not in looked)
        steps.append([f"Look at the {len(fills)} repair preview(s) beside the damaged frames "
                      f"({len(fills) - len(unseen) - skipped} looked at so far"
                      + (f"; {skipped} left out, their frames unreadable" if skipped else "")
                      + "): whether a repair will do, before anything is recaptured or spliced -- no blink is "
                        "needed for this",
                      f"$ {tool} build --findings {q_root} --dir {previews}",
                      f"$ {tool} serve --dir {previews}"])
    to_blink = blink_align.repairs_to_blink(root)
    if to_blink:
        steps.append([f"Blink the {to_blink} decided finding(s) to be spliced or recaptured, or ticked misaligned, "
                      f"where nothing vouches for the DVD frame -- ticked misaligned, at a break, or where the "
                      f"judge's alignment check did not hold on both sides -- before anything is cut; elsewhere "
                      f"the survey and that check have settled it, and a repair, made on the DV's own frame, "
                      f"needs none",
                      "Save Offset in each blink; the blink's result is written onto the finding.",
                      f"$ {blink} --repairs --walk"])
        blinks.append(len(steps))
    if changed:
        steps.append([(f"Last, once {step_names(blinks)} {'is' if len(blinks) == 1 else 'are'} done: copy"
                       if blinks else "Copy")
                      + f" the corrected alignments of {len(changed)} tape(s) into the archive",
                      "Each copy beside a DVD is kept as a backup before it is replaced. If the drive holding the "
                      "DVDs is mounted read-only, remount it read-write first "
                      "(sudo mount -o remount,rw <its mount point>), and read-only again after.",
                      f"$ {shlex.quote(os.path.join(REPO, TOOL))} --root {q_root} --copy-alignments"])
    if not steps:
        out.append("Nothing waits: every finding is decided, every decided finding blinked, and the archive "
                   "holds the corrected alignments.")
        return out
    # Whether anything is left to blink is said in so many words, either way.
    if blinks:
        said = f"Blinks: still to make, in {step_names(blinks)} below."
    else:
        said = ("Blinks: none to make. Every blink against the DVD that the alignment and the decided findings "
                "call for has been made" + (", and step 1 installs the saves still waiting." if waiting else " and installed."))
    out += textwrap.wrap(said, 100, subsequent_indent="        ")
    out.append("Next, in order:")
    for n, (what, *lines) in enumerate(steps, 1):
        out += textwrap.wrap(f"{n}. {what}.", 100, initial_indent="  ", subsequent_indent="     ")
        for line in lines:
            # A command stays on one line, whole, to be copied as printed.
            out += [f"       {line[2:]}"] if line.startswith("$ ") else \
                textwrap.wrap(line, 100, initial_indent="     ", subsequent_indent="     ")
    return out


def write_plan(root: str) -> str:
    """REVIEW_PLAN.md at the root: what to settle first (alignment points,
    tapes to rebuild), then every tape in turn with its events in the order
    they occur on it -- each labelled with what the classifier proposes, the
    ones that need a decision carrying boxes and a note line, the rest a
    line each. Regenerated from the findings.tsv files, so it follows them.
    RECAPTURE_PLAN.md and each tape's recapture/ links are refreshed with
    it."""
    # Every decision in the plans goes into the ledger before anything is
    # left out of them: a finding the plans then do not list keeps it.
    rows = plan_rows(root)
    record_plan_decisions(root, rows)
    aside: list[dict] = []
    rows = listed_rows(root, rows, aside)
    timelines = {}
    for tape in sorted({r["tape"] for r in rows}):
        if os.path.isdir(os.path.join(root, tape)):
            link_recaptures(os.path.join(root, tape))
            timelines[tape] = link_timeline(os.path.join(root, tape))
    # Both plans' marks are read before either plan is rewritten, so a mark
    # made in one reaches the other.
    decisions = shared_decisions(root)
    confirmed, unmatched = confirmed_for_plan(root, rows)
    decisions.update(confirmed)
    decisions.update({e["key"]: confirmed_decision(e) for e in unmatched})
    # An item whose text changed since it was decided gets its decision
    # back from the ledger, by its event.
    decisions.update(ledger_decisions(root, rows, decisions))
    write_recapture_plan(root, rows, decisions)
    item = plan_item

    def span(r):
        if not r["rows"]:
            return 480
        a, b = r["rows"].split("-")
        return int(b) - int(a) + 1

    blink = f"{BLINK} --root {shlex.quote(root)}"
    out = ["# How to review this", "",
           f"What each tool and option does: [{README}]({README})", ""]
    if aside:
        out += [gap_line(aside), ""]
    waiting = pending_alignment_points(root)
    if waiting.total or waiting.installable:
        # Where the DVD is mapped decides every DVD verdict below, so the
        # alignment is settled first -- by blinks, never from stills.
        out += [(f"## Step 0 -- Blink the {waiting.total} alignment point(s) still open" if waiting.total
                 else f"## Step 0 -- Install the {waiting.installable} blinked proposal(s)"), "",
                "Do this before working through the tapes below: where the DVD is mapped",
                "decides every DVD verdict in them. A still can show how bad a defect is, not",
                "that two transfers are paired frame for frame; only a blink sets the",
                "alignment.", ""]
    if waiting.installable:
        out += [f"{waiting.installable} proposal(s) have been blinked in a walk whose saves are not installed",
                "yet (a walk installs a tape's saves as it moves off it, and the rest when it",
                "ends). Install them:", "",
                *run_in_repo(f"{blink} --install"), ""]
    if waiting.proposed:
        out += [f"{waiting.proposed} point(s) are proposals from the DVD comparison -- where the two",
                "transfers lined up at a recording break or at a defect both carry. Each is",
                "blinked at the offset it proposes; Save Offset, nudged where the pictures say",
                "so (at nudge 0 too), installs the measured offset:", "",
                *run_in_repo(f"{blink} --proposals --walk"), ""]
    if waiting.legacy:
        out += [f"{waiting.legacy} point(s) sit in a working alignment with no blink behind them, so no",
                "build uses that file -- those tapes are judged against the read-only archive",
                "until each is blinked:", "",
                *run_in_repo(f"{blink} --points --walk"), ""]
    if waiting.total or waiting.installable:
        out += ["Then rebuild the tapes whose alignment the blinks changed -- the walk names",
                "them as it installs, and so does this plan once regenerated:", "",
                *run_in_repo(f"{EXAMPLE} TAPE ..."), "",
                "Leave out --scan and --rescan: the build reuses each tape's kept scan under",
                "_inputs/ and re-judges its events against the corrected alignment, which",
                "costs minutes a tape rather than a scan.", ""]
    due = tapes_due_rebuild(root)
    if due:
        # Blinked points change nothing until the tape is judged again, so
        # every verdict below for these tapes still uses the old model.
        out += [f"## Rebuild {len(due)} tape(s) before deciding their items", "",
                "Their last build judged them with an alignment a blink has since changed --",
                "a point measured that it did not have, a point it used since replaced, or an",
                "on-DVD verdict resting on a match at a replaced offset -- so their items",
                "below may change:", ""]
        out += [f"- {tape}: {n} change(s)" for tape, n in due]
        out += ["", *run_in_repo(f"{EXAMPLE} " + " ".join(shlex.quote(tape) for tape, _ in due)), "",
                "Leave out --scan and --rescan: the build reuses each tape's kept scan under",
                "_inputs/ and re-judges its events, which costs minutes a tape rather than a",
                "scan, then regenerates this plan. Your ticks, notes and findings.tsv",
                "reviews are carried over.", ""]
    changed = accepted_alignment_changes(root)
    if changed:
        out += [f"The working alignment of {len(changed)} pair(s) differs from the archive's. Before",
                "--copy-alignments copies it back, blink where it moved furthest (--list shows the",
                "regions without extracting anything):", ""]
        out += run_in_repo(f"{blink} --changes --walk") + [""]
    out += ["Each tape below lists its events in the order they occur on the tape. The",
           "first line under each says what the findings propose, in the colour its",
           "still's banner uses: SPLICE teal, RECAPTURE red, REPAIR orange, INSPECT",
           "yellow, MISSED purple, and MINOR green and ACCEPT blue, which propose nothing",
           "be done. On a tape with no DVD transfer every defect's source is unknown: a",
           "recapture is offered, but whether it helps cannot be known in advance.", "",
           "Each item links its stills and has the same boxes in the same order: tick",
           "what the moment needs -- splice where another capture holds the moment,",
           "recapture, repair or ignore, or undecided to see it again next time -- and write on the note line why: what the stills",
           "showed, what you want done. The item's first line says what it proposes;",
           "ticking a box is the decision. A moment whose damage both transfers share is a repair or an",
           "ignore, never a recapture. Tick `misaligned` when the DV and DVD rows are not",
           "the same moment, or the verdict hangs on whether they are: the moment is",
           "blinked before anything is done, and once the alignment is corrected a",
           "rebuild judges it again. The GUI shows the stills and writes the same boxes",
           "and note into this file:", "",
           *run_in_repo(f"{GUI} --root {shlex.quote(root)}"), "",
           "Every DVD verdict rests on the alignment, and a single wrong point misplaces",
           "the DVD for every event between its neighbours. Survey it once -- a blink",
           f"either side of each break, one every {SURVEY_MINUTES:g} minutes between, one at each point",
           "no blink has measured or confirmed yet, and one at each proposal (`--list`",
           "counts them first) -- saving every blink, at nudge 0 too. A point confirmed",
           "stays, one nudged is replaced by the blink's reading. Then one rebuild judges",
           "every event against a checked model:", "",
           *run_in_repo(f"{blink} --survey --walk"), "",
           "The walk opens in the browser on the first blink; Save Offset (at nudge 0 too)",
           "records the save and shows the next blink, tape after tape. Ctrl-C stops it;",
           "the same command carries on where it stopped, leaving out what is saved. Each",
           "tape's saves are installed as the walk moves off it, the rest when it ends;",
           "saves from blinks opened on their own are installed with:", "",
           *run_in_repo(f"{blink} --install"), "",
           "Before anything is spliced or recaptured, blink each event decided for one",
           "where nothing vouches for the DVD frame the decision rests on -- at a break,",
           "or where the comparison's own alignment check did not hold on both sides --",
           "and each ticked `misaligned`. Elsewhere the survey and that check have",
           "settled it.",
           "A repair is made on the DV's own frame and needs no blink:",
           f"look at it beside its fill instead ({PREVIEW}).",
           "Save Offset in each blink (at nudge 0 too); the install",
           "writes what the blink showed onto the item -- the frame confirmed, or",
           "`misaligned` ticked and the alignment corrected, which puts the tape on the",
           "rebuild list above:", "",
           *run_in_repo(f"{blink} --repairs --walk"), "",
           "Ticks and notes survive regeneration and are shared with",
           "[RECAPTURE_PLAN.md](RECAPTURE_PLAN.md), which lists each tape's recapture",
           "moments on their own. The `review` column of the tape's findings.tsv",
           "(confirmed-dv-only | confirmed-shared | normal-scene | uncertain) records what",
           "you saw.", "",
           "What to look at: the large picture at the top of a still is the event frame",
           "-- DV beside DVD when the tape has one -- red marks at both margins level with",
           "the damaged rows; the strip beneath places the moment. In a `_rows.png` the",
           "damaged rows are magnified, and the amber band under each event frame is a",
           "measurement, not a picture: a dropout is a bright line across it, and the",
           "DVD's band at the same moment shows whether the tape has the same line. A",
           "MISSED still shows the marked frame outlined with two frames either side;",
           "when the mark was made on another capture of the tape there is a row for",
           "each -- SEEN (the capture you marked) and SCANNED (this capture) -- and a",
           "glitch on SEEN alone is that playback's own, one on SCANNED too a detector",
           "miss.", ""]

    def tape_item(r):
        what = ACTION_LABELS.get(r["action"], r["action"].upper())
        if r["action"] == "missed":
            return "\n".join([f"- {item_key(r)} -- {plan_links(r)}",
                              f"  - {what}", f"  - {r['source']}"] + decide_block(decide_actions(r),
                                                                                   proposed=proposed_box(r)))
        details = [what]
        if r["action"] == "splice":
            details.append(f"donor: {r.get('donor', '')}")
        elif r["action"] == "recapture":
            details.append(repair_if_recapture_fails(r))
            if r.get("donor"):
                details.append(f"donor: {r['donor']}")
        elif r.get("donor"):
            details.append(f"donor: {r['donor']}")
        return item(r, details, suffix=f"  [{span(r)} rows]" if r["action"] == "repair" else "")

    def when(r):
        try:
            return (int(r.get("dv_frame") or 0), int(r.get("index") or 0))
        except ValueError:
            return (0, 0)

    tapes = sorted({r["tape"] for r in rows})
    totals = {}
    for r in rows:
        totals[r["action"]] = totals.get(r["action"], 0) + 1
    out += [f"## Tapes -- {len(tapes)}, oldest first", "",
            f"{sum(totals.get(a, 0) for a in DECIDED_ACTIONS)} events propose an action ("
            + ", ".join(f"{totals[a]} {a}" for a in DECIDED_ACTIONS if totals.get(a)) + "); "
            f"{sum(n for a, n in totals.items() if a not in DECIDED_ACTIONS)} propose nothing to do "
            f"(minor, accept).", ""]
    for tape in tapes:
        mine = [r for r in rows if r["tape"] == tape]
        decide = [r for r in mine if r["action"] in DECIDED_ACTIONS]
        counts = {}
        for r in decide:
            counts[r["action"]] = counts.get(r["action"], 0) + 1
        out.append(f"- {short_tape(tape)}: {len(decide)} propose an action"
                   + (" (" + ", ".join(f"{counts[a]} {a}" for a in DECIDED_ACTIONS if counts.get(a)) + ")"
                      if decide else "") + f", {len(mine) - len(decide)} propose nothing to do")
    for tape in tapes:
        mine = sorted((r for r in rows if r["tape"] == tape), key=when)
        decide = sum(1 for r in mine if r["action"] in DECIDED_ACTIONS)
        dv = ""
        try:
            with open(os.path.join(root, tape, "verdicts.json"), encoding="utf-8") as fh:
                dv = json.load(fh).get("dv", "")
        except (OSError, ValueError):
            pass
        out += ["", f"{TAPE_HEADING}{short_tape(tape)} -- {decide} propose an action, "
                f"{len(mine) - decide} propose nothing to do", ""]
        if dv:
            out += [f"capture: `{dv}`", ""]
        if timelines.get(tape):
            out += [f"overview: [{tape}/timeline/]({tape}/timeline/) -- one still per event, in order; open "
                    f"[the first]({tape}/timeline/{timelines[tape]}) in an image viewer and page through", ""]
        out += [tape_item(r) for r in mine]
    out += ["", "Events the DVD shows the same pictures for are set aside without stills (the "
            "detector flagging the footage itself)"
            + ("; they are listed above as DISMISS because --include-all was given." if totals.get("dismiss")
               else "; `--include-all` lists them."),
            "Open one or two ACCEPT stills at random to confirm the DVD row shows what the DV row shows.", "",
            "## Coverage", ""]
    for f in sorted(glob.glob(os.path.join(root, "*", "coverage.json"))):
        if os.path.basename(os.path.dirname(f)).endswith((".building", ".previous")):
            continue
        with open(f, encoding="utf-8") as fh:
            c = json.load(fh)
        tape = short_tape(os.path.basename(os.path.dirname(f)))
        if c["scope"].startswith("full scan"):
            what = (f"full scan, {c['scan_events']} events"
                    + (f" in {c['clusters']} clusters" if c.get("clusters") else "")
                    + ("; every event judged" if c.get("all_events") else
                       "; one representative per cluster judged, the rest not shown, but every event of a "
                       "cluster whose decided event was acted on (--all-events judges all)"))
            if "representatives only" in c["scope"]:
                what = (f"scanned throughout, but only the {c['scan_events']} cluster representatives were kept; "
                        f"the other events are not available to judge (--scan again for a full record)")
        else:
            what = "marks and notes only: the rest of the tape is unexamined"
        out.append(f"- {tape}: {what}")
    out += ["", "This scans a tape throughout (about 10 minutes for a two-hour tape, and as long",
            "again to judge what it finds) and keeps the scan:", ""]
    out += run_in_repo(f"{EXAMPLE} --scan TAPE") + [""]
    out += confirmed_section(unmatched)
    out += ["This plan is regenerated by:", ""]
    out += run_in_repo(f"{TOOL} --root {shlex.quote(root)} --write-plans") + [""]
    path = os.path.join(root, "REVIEW_PLAN.md")
    write_decided(path, out, decisions)
    settle_review_ledger(root, rows)
    return path


ANCHOR_EVENT = re.compile(r"\b(break|defect) anchor, event #(\d+)\b")
POINT_NEAR = 0.1


def same_alignment_point(a: dict, b: dict) -> bool:
    """The same measured point, ignoring review/provenance fields."""
    try:
        return abs(float(a["secs"]) - float(b["secs"])) < 0.000001 and \
               abs(float(a["offset"]) - float(b["offset"])) < 0.000001
    except (KeyError, TypeError, ValueError):
        return False


def unreviewed_points(working: str, archive: str) -> list[dict]:
    """The points in a working alignment that nothing has passed.

    A working alignment is what the next build measures against, so
    everything in it must be either a point of the read-only archive it was
    copied from or one installed by a blink, which blink_align.py stamps with
    `reviewed_at` (a working alignment carried over from an older tree keeps
    the stamps its own review gave). Anything else is a proposal sitting in
    the place an accepted alignment belongs -- how the oldest tooling wrote
    its updates, merging its own anchors straight into this file -- and is
    blinked (blink_align.py --points), not read as though it had been."""
    def read_points(path: str, role: str) -> list[dict]:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError, TypeError) as exc:
            raise ValueError(f"cannot verify {role} alignment {path}: {exc}") from exc
        if not isinstance(data, dict):
            raise ValueError(f"cannot verify {role} alignment {path}: top level is not an object")
        points = data.get("offset_points")
        if not isinstance(points, list) or not all(isinstance(point, dict) for point in points):
            raise ValueError(f"cannot verify {role} alignment {path}: offset_points is not a list of objects")
        return points

    points = read_points(working, "working")
    accepted = read_points(archive, "archive")
    return [p for p in points
            if not p.get("reviewed_at")
            and not any(same_alignment_point(p, a) for a in accepted)]


def alignment_to_build_against(root: str, archive: str) -> tuple[str, list[dict]]:
    """(the alignment this pair's next build should use, its unreviewed
    points). The pair's working alignment when a human has passed everything
    in it, otherwise the read-only archive, which nothing unreviewed has
    reached."""
    working = os.path.join(os.path.abspath(root), ALIGNMENT_DIR,
                           f"{pair_name(archive)}.alignment.json")
    if not os.path.isfile(working):
        return os.path.abspath(archive), []
    pending = unreviewed_points(working, archive)
    return (os.path.abspath(archive) if pending else working), pending


def pair_name(alignment_path: str) -> str:
    parent = os.path.basename(os.path.dirname(os.path.abspath(alignment_path)))
    return parent.removesuffix(".annotations")


def review_dir_for(update: str) -> str:
    suffix = ".alignment.json"
    return update[:-len(suffix)] + ".review" if update.endswith(suffix) else update + ".review"


def _link_or_copy(src: str, dst: str) -> None:
    """Keep review evidence independent of later tape-folder rebuilds."""
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def _atomic_copy(source: str, target: str) -> None:
    """Copy JSON to a writable working file without exposing a partial file."""
    directory = os.path.dirname(os.path.abspath(target))
    fd, temporary = tempfile.mkstemp(prefix=".alignment.", suffix=".tmp", dir=directory)
    os.close(fd)
    try:
        shutil.copyfile(source, temporary)
        mode = stat.S_IMODE(os.stat(source).st_mode) | stat.S_IWUSR
        os.chmod(temporary, mode)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def _preserve_still(src: str, building: str) -> str:
    """Put one still in the review folder and return the name it went under.

    Two builds name their stills for the tape and the moment, so a proposal
    carried from an earlier build and a fresh one for the same moment arrive
    under the same name while being different pictures. The second one keeps
    its own copy rather than quietly becoming the first: a reviewer shown
    the wrong picture would accept or decline the wrong anchor."""
    name = os.path.basename(src)
    dst = os.path.join(building, name)
    if not os.path.exists(dst):
        _link_or_copy(src, dst)
        return name
    if os.path.samefile(src, dst):
        return name
    stem, ext = os.path.splitext(name)
    for n in itertools.count(1):
        name = f"{stem}.earlier-{n}{ext}"
        dst = os.path.join(building, name)
        if not os.path.exists(dst):
            _link_or_copy(src, dst)
            return name
        if os.path.samefile(src, dst):
            return name


def _carry_pending_points(review_dir: str, building: str, target: str,
                          fresh: list[dict]) -> list[dict]:
    """The previous review folder's points that are still to be blinked,
    with the stills that proposed them, so a rebuild does not lose them.

    A rebuild proposes whatever this run's events produced. A point the last
    build proposed and no blink has settled may not be among them -- a
    threshold moved, an event dropped out, a cluster chose another
    representative -- and replacing the folder wholesale would take it and
    its preserved stills with it, silently. A point a blink has measured or
    confirmed at its moment (blinked_at) is decided and not carried, and so
    is one a blink replaced (declined); a point this run proposes again is
    carried by the fresh record instead. Declined and proposed again are
    judged by landmark (same_moment), as open_proposals judges a decline: a
    rebuild measures the same defect or break a few milliseconds away. A
    point proposed again is the same only on the same side (`which`): a
    break's before and after anchors lie close together but check
    different scenes, so a fresh one never stands in for the other."""
    manifest_path = os.path.join(review_dir, "manifest.json")
    if not os.path.isfile(manifest_path):
        return []
    try:
        with open(manifest_path, encoding="utf-8") as fh:
            old = json.load(fh)
        accepted = []
        if os.path.isfile(target):
            with open(target, encoding="utf-8") as fh:
                accepted = json.load(fh).get("offset_points") or []
    except (OSError, ValueError, TypeError) as exc:
        print(f"WARNING: previous alignment review could not be read ({exc}); "
              f"any point pending in it is lost", file=sys.stderr)
        return []
    turned_down = declined_points(target)
    fps = float(old.get("dv_fps") or 30000 / 1001)
    carried = []
    for record in old.get("points", []):
        point = record.get("point", record)
        if blinked_at(point, accepted):
            continue                  # settled, by a blink at its moment
        if any(cls.same_moment(point, p, fps) for p in turned_down):
            continue                  # decided, by being turned down
        if any(r.get("which") == record.get("which") and cls.same_moment(point, r.get("point", r), fps)
               for r in fresh):
            continue
        item = dict(record)
        # The event number belongs to the build that proposed it. Another
        # build numbers its own events, and the same number there is another
        # moment entirely, so the group a reviewer answers for is carried
        # with the record rather than read off the number again.
        item.setdefault("group", f"{old.get('build') or old.get('created_at') or 'earlier'}"
                                 f"#{item.get('event')}")
        item.setdefault("carried_from", old.get("created_at") or "")
        names = []
        for still in item.get("stills", []):
            src = os.path.join(review_dir, os.path.basename(still))
            if not os.path.isfile(src):
                continue
            names.append(_preserve_still(src, building))
        item["stills"] = names
        carried.append(item)
    return carried


def publish_alignment_update(staged: str, target: str, source: str, archive: str,
                             verdicts_path: str) -> None:
    """Publish pending points separately from the accepted working alignment."""
    with open(verdicts_path, encoding="utf-8") as fh:
        verdicts = json.load(fh)
    records = verdicts.get("alignment_points_added") or []
    by_event = {int(r["index"]): r for r in verdicts.get("results", [])}
    review_dir = review_dir_for(target)
    building = review_dir + ".building"
    previous = review_dir + ".previous"
    shutil.rmtree(building, ignore_errors=True)
    os.makedirs(building)
    shutil.copyfile(staged, os.path.join(building, "proposal.json"))
    created_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    # An identity for this build's proposals that does not depend on the
    # clock: two builds a second apart still number their events from one,
    # and a group a reviewer answers for must never span both.
    build = uuid.uuid4().hex[:8]
    manifest_records = []
    for record in records:
        item = dict(record)
        item["group"] = f"{build}#{item.get('event')}"
        event = by_event.get(int(item["event"]), {})
        names = []
        for rel in event.get("stills", []):
            src = rel if os.path.isabs(rel) else os.path.join(os.path.dirname(verdicts_path), rel)
            if not os.path.isfile(src):
                continue
            names.append(_preserve_still(src, building))
        item["stills"] = names
        manifest_records.append(item)
    carried = _carry_pending_points(review_dir, building, target, manifest_records)
    if carried:
        print(f"Alignment: kept {len(carried)} point(s) an earlier build proposed and this one did not "
              f"(the Proposed line below says whether any is still to blink)")
    manifest_records += carried
    manifest = {
        "version": 1,
        "created_at": created_at,
        "build": build,
        "alignment": os.path.abspath(target),
        "archive_alignment": os.path.abspath(archive),
        "update": os.path.basename(target),
        "proposal": "proposal.json",
        "dv": verdicts.get("dv"),
        "dvd": verdicts.get("dvd"),
        "dv_fps": verdicts.get("dv_fps", 30000 / 1001),
        "points": manifest_records,
    }
    with open(os.path.join(building, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2)
        fh.write("\n")

    # The top-level file is the accepted, writable alignment consumed by the
    # next build and later copied to the archive by --copy-alignments. It starts as the
    # alignment this build used; unreviewed points exist only in proposal.json.
    if not os.path.exists(target):
        _atomic_copy(source, target)
    if os.path.isdir(previous):
        shutil.rmtree(previous)
    if os.path.isdir(review_dir):
        os.rename(review_dir, previous)
    try:
        os.rename(building, review_dir)
    except OSError:
        if os.path.isdir(previous) and not os.path.isdir(review_dir):
            os.rename(previous, review_dir)
        raise
    shutil.rmtree(previous, ignore_errors=True)
    os.remove(staged)


def declined_path(update: str) -> str:
    """Where a pair's declined points are kept, beside its working alignment."""
    return update.removesuffix(".alignment.json") + ".declined.json"


def _load_declined(path: str) -> tuple[dict | None, str]:
    return cls.load_declined(path)


def declined_points(update: str) -> list[dict]:
    """The points a reviewer has already turned down for this pair."""
    path = declined_path(update)
    record, complaint = _load_declined(path)
    if complaint:
        print(f"WARNING: {path}: {complaint}; the points it holds will be offered again",
              file=sys.stderr)
    if record is None:
        return []
    return [r.get("point", r) for r in record.get("points") or []]


def record_decline(update: str, records: list[dict], by: str = "") -> str:
    """Remember that these points were turned down, so the next review does
    not ask again.

    A decline is a decision and has to outlive the sitting it was made in:
    without this, every point a reviewer says no to comes back in full at the
    next review and at every review after it, which for a tree of a hundred
    and more proposals means the same evening twice. The file is JSON and
    each entry keeps its point, its event and when it was declined, so
    reconsidering one is deleting a line."""
    path = declined_path(update)
    # pair_name() reads the folder an archive alignment sits in; a working
    # alignment is named for its pair instead.
    kept = {"version": 1, "pair": os.path.basename(update).removesuffix(".alignment.json"),
            "points": []}
    found, complaint = _load_declined(path)
    if complaint:
        # Decisions already made are not overwritten on the strength of a
        # file this tool cannot read: it is kept, named, and reported, so
        # the points it holds can be recovered rather than asked again.
        spoiled = f"{path}.unreadable-{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}"
        os.replace(path, spoiled)
        print(f"WARNING: {path}: {complaint}; kept as {os.path.basename(spoiled)} and started afresh",
              file=sys.stderr)
    elif found is not None:
        kept = found
    kept.setdefault("points", [])
    if kept["points"] is None:
        kept["points"] = []
    have = [r.get("point", r) for r in kept["points"]]
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for record in records:
        point = record.get("point", record)
        if any(same_alignment_point(point, old) for old in have):
            continue
        kept["points"].append({"point": point, "event": record.get("event"),
                               "which": record.get("which"), "dv_secs": record.get("dv_secs"),
                               "dvd_secs": record.get("dvd_secs"), "declined_at": stamp,
                               "declined_by": by or f"build_dropout_findings {__version__}"})
    _write_json(path, kept, prefix=".declined.")
    return path


def _write_alignment(working: str, current: dict) -> None:
    """Replace an alignment file in one step: a half-written one is what the
    next build would measure against."""
    _write_json(working, current)


def _write_json(path: str, data: dict, prefix: str = ".alignment.") -> None:
    """Write a record in one step, through a temporary file in the same
    directory: a decision record truncated by an interruption is worse than
    no record at all, because what it loses is every decision already made
    and the loss shows only as the questions coming back."""
    directory = os.path.dirname(os.path.abspath(path))
    mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o644
    fd, temporary = tempfile.mkstemp(prefix=prefix, suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
        directory_fd = os.open(directory, os.O_RDONLY)
        try:
            try:
                os.fsync(directory_fd)
            except OSError:
                # Some archive filesystems do not implement directory fsync;
                # the file itself was flushed before the atomic replacement.
                pass
        finally:
            os.close(directory_fd)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def print_rebuild_hint(tapes: set[str]) -> None:
    """Name the build that puts newly blinked alignment points to use."""
    if not tapes:
        return
    names = " ".join(shlex.quote(t) for t in sorted(tapes))
    print(f"\nBlinked points change the alignment of: {names}\n"
          f"Rebuild those tapes so their events are judged against it -- the kept scans\n"
          f"are reused, so no --scan -- and the build regenerates REVIEW_PLAN.md:\n\n"
          f"    cd {shlex.quote(REPO)}\n"
          f"    {EXAMPLE} {names}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Build or update one tape's folder of dropout findings.",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    parser.add_argument("--root", default=DEFAULT_ROOT, metavar="DIR",
                        help=f"the findings tree (default: {DEFAULT_ROOT})")
    parser.add_argument("--dv", metavar="FILE", help="the tape's DV capture")
    parser.add_argument("--alignment", metavar="FILE",
                        help="alignment.json of the tape's DV/DVD pair, when the tape has a DVD transfer: "
                             "its events are then also judged against the DVD. Without it the findings "
                             "come from the DV alone")
    parser.add_argument("--archive-alignment", metavar="FILE",
                        help="read-only archive alignment the working alignment was copied from "
                             "(default: --alignment)")
    parser.add_argument("--add-shown-frames", action="store_true",
                        help="record in every tape's findings.tsv the frame each finding's stills show large "
                             "(its blinks are centred on it), from verdicts.json without judging again, and stop")
    parser.add_argument("--write-plans", action="store_true",
                        help="write REVIEW_PLAN.md and RECAPTURE_PLAN.md at the root from every tape's "
                             "findings.tsv and stop")
    parser.add_argument("--alignment-in-use", metavar="FILE",
                        help="print the alignment a build of this pair should measure against -- the "
                             "working copy under the root, else this archive file -- and stop. Takes the "
                             "pair's archive alignment.json")
    parser.add_argument("--copy-alignments", action="store_true",
                        help="copy every corrected working alignment over the alignment kept beside its "
                             "DVD (<pair>.annotations/alignment.json), keeping each old copy as a backup, "
                             "and stop. Checks every pair first and copies nothing if any is not ready; "
                             "asks before writing")
    parser.add_argument("-y", "--yes", action="store_true",
                        help="--copy-alignments: copy without asking")
    parser.add_argument("--scan", action="store_true", help="scan the whole tape (kept under _inputs/)")
    parser.add_argument("--rescan", action="store_true", help="scan the whole tape again even if a scan is kept")
    parser.add_argument("--events", action="append", default=[], metavar="FILE",
                        help="an events JSON to include (repeatable); its \"note\" becomes the source")
    parser.add_argument("--marks", action="append", default=[], metavar="TSV",
                        help="a glitches.tsv of hand-recorded moments (repeatable)")
    parser.add_argument("--marks-capture", metavar="FILE",
                        help="the capture the marks were made on, when not --dv")
    parser.add_argument("--donor", action="append", default=[], metavar="FILE",
                        help="another capture of the same tape (repeatable): every event not shown to be on "
                             "the tape is looked for there, and one the donor is clean at becomes a splice from it")
    parser.add_argument("--donor-start", action=DonorStart, type=float, default={}, metavar="SECONDS",
                        help="where the --donor given just before starts on this capture's timeline, for one "
                             "that is not a capture of the tape from the same point: a fragment captured from "
                             "later in the tape starts later (positive), a capture this one is a fragment of "
                             "earlier (negative), taken to the nearest frame; 0 when not given")
    parser.add_argument("--all-events", action="store_true",
                        help="judge every event of a full scan, not one representative per cluster")
    parser.add_argument("--include-all", action="store_true",
                        help="also list and draw the events the DVD shows the same pictures for "
                             "(the detector flagging the footage itself; set aside by default)")
    parser.add_argument("--tile-width", type=int, default=cls.TILE_WIDTH_DEFAULT, metavar="PX",
                        help=f"width of each frame tile in the stills (default: {cls.TILE_WIDTH_DEFAULT})")
    parser.add_argument("--cluster-window", type=float, default=30.0, metavar="SECS",
                        help="seconds within which a full scan's line events form one cluster (default: 30)")
    parser.add_argument("-V", "--version", action="version", version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    if args.yes and not args.copy_alignments:
        parser.error("--yes is used only with --copy-alignments")
    if args.copy_alignments:
        return copy_alignments(args.root, args.yes)
    if args.alignment_in_use:
        if not os.path.isfile(args.alignment_in_use):
            sys.exit(f"[ERROR] not found: {args.alignment_in_use}")
        try:
            use, pending = alignment_to_build_against(args.root, args.alignment_in_use)
        except ValueError as exc:
            sys.exit(f"[ERROR] {exc}")
        if pending:
            print(f"WARNING: {os.path.join(os.path.abspath(args.root), ALIGNMENT_DIR)}"
                  f"/{pair_name(args.alignment_in_use)}.alignment.json holds {len(pending)} point(s) "
                  f"no blink measured; building against the archive instead. Blink them with "
                  f"{BLINK} --points --walk.", file=sys.stderr)
        print(use)
        return 0
    if args.add_shown_frames:
        if not shutil.which("ffmpeg"):
            sys.exit("[ERROR] ffmpeg is needed to read the frames: not found on PATH")
        filled, failed, stale = add_shown_frames(os.path.abspath(args.root))
        print(f"Shown frames: {filled} finding(s) filled in")
        for what in stale:
            print(f"  [WARN] {what}; the tape's next build redraws it", file=sys.stderr)
        for what in failed:
            print(f"  [ERROR] left blank: {what}", file=sys.stderr)
        return 1 if failed else 0
    if args.write_plans:
        print(f"Plan:      {write_plan(os.path.abspath(args.root))}")
        print(f"           {os.path.join(os.path.abspath(args.root), 'RECAPTURE_PLAN.md')}")
        print()
        print("\n".join(next_steps(os.path.abspath(args.root))))
        return 0
    if not args.dv:
        parser.error("--dv is required (or --write-plans / --alignment-in-use / --copy-alignments)")
    dd.require_tools("ffmpeg", "ffprobe")
    for path in [args.dv] + ([args.alignment] if args.alignment else []) \
            + ([args.archive_alignment] if args.archive_alignment else []) \
            + args.events + args.marks + args.donor + \
            ([args.marks_capture] if args.marks_capture else []):
        if not os.path.isfile(path):
            sys.exit(f"[ERROR] not found: {path}")
    if args.archive_alignment and not args.alignment:
        parser.error("--archive-alignment needs --alignment")

    tape = tape_of(args.dv)
    root = os.path.abspath(args.root)
    final_dir = os.path.join(root, tape)
    inputs = os.path.join(root, "_inputs")
    updates = os.path.join(root, ALIGNMENT_DIR)
    for d in (inputs,) + ((updates,) if args.alignment else ()):
        os.makedirs(d, exist_ok=True)
    # Built in a staging folder and published only when every step has
    # succeeded, so a failed rebuild leaves the previous folder -- and the
    # reviews written into its findings.tsv -- untouched.
    out_dir = final_dir + ".building"
    if os.path.isdir(out_dir):
        shutil.rmtree(out_dir)
    os.makedirs(out_dir)
    try:
        build(args, tape, root, out_dir, inputs, updates)
    except BaseException:
        shutil.rmtree(out_dir, ignore_errors=True)
        raise
    # An earlier run may have been interrupted after the old folder stepped
    # aside and before the new one took its place: the reviews are then in
    # <tape>.previous, and it must not be discarded before they are read.
    previous = final_dir + ".previous"
    old_head, old_rows = read_findings(os.path.join(final_dir, "findings.tsv"))
    if not old_rows:
        old_head, old_rows = read_findings(os.path.join(previous, "findings.tsv"))
    head, rows = read_findings(os.path.join(out_dir, "findings.tsv"))
    if rows:
        carried = carry_reviews(old_rows, rows)
        write_findings(os.path.join(out_dir, "findings.tsv"), head, rows)
        if carried:
            print(f"Reviews:   {carried} carried over from the previous findings")
    # Every splice, recapture and repair decided so far goes into the
    # ledger now, with its stills, while the old folder still holds them:
    # the rebuilt findings may not include the defects they were made on.
    held = record_plan_decisions(root)
    if held:
        print(f"Confirmed: {held} confirmed defect(s) kept in {os.path.join(root, CONFIRMED)}")
    # The old folder steps aside, the new one takes its place, and only
    # then is the old one removed; if the second rename fails the old
    # folder is put back and the staging folder left for inspection.
    if os.path.isdir(final_dir):
        if os.path.isdir(previous):
            shutil.rmtree(previous)             # a leftover, its reviews already read above
        os.rename(final_dir, previous)
    try:
        os.rename(out_dir, final_dir)
    except OSError:
        if os.path.isdir(previous) and not os.path.isdir(final_dir):
            os.rename(previous, final_dir)
        raise
    shutil.rmtree(previous, ignore_errors=True)
    # The points the DVD comparison proposes are published with the folder:
    # staged inside it, then moved beside the pair's working alignment with
    # their stills. They are where to blink, never offsets to take: only a
    # blink's save changes the working alignment.
    if args.alignment:
        archive_alignment = args.archive_alignment or args.alignment
        pair = pair_name(archive_alignment)
        staged = os.path.join(final_dir, "alignment_update.json")
        target = os.path.join(updates, f"{pair}.alignment.json")
        if os.path.exists(staged):
            publish_alignment_update(staged, target, args.alignment, archive_alignment,
                                     os.path.join(final_dir, "verdicts.json"))
            waiting = undecided_proposals(root, target)
            if waiting:
                print(f"Proposed:  {waiting} alignment point(s) to blink:\n"
                      f"           {shlex.quote(os.path.join(REPO, BLINK))} --root {shlex.quote(root)} "
                      f"--proposals --walk")
            else:
                print("Proposed:  every proposed alignment point has been blinked")
    print(f"Findings:  {os.path.join(final_dir, 'findings.tsv')}")
    return 0


def build(args, tape: str, root: str, out_dir: str, inputs: str, updates: str) -> None:
    """Every step of one tape's folder, into `out_dir`."""
    fps = dd.probe_fps(args.dv)
    # A tape with a DVD transfer is judged against it too; one without is
    # judged from the DV alone, and everything below that shows or maps the
    # DVD leaves it out.
    alignment, dvd, sign = None, None, 1
    if args.alignment:
        with open(args.alignment, encoding="utf-8") as fh:
            alignment = json.load(fh)
        dvd_path, sign = cls.resolve_dvd(alignment, "auto")
        dvd = str(dvd_path)

    events: list[dict] = []
    scan_json = os.path.join(inputs, f"{tape}.scan.json")
    if args.scan or args.rescan:
        if args.rescan or not os.path.exists(scan_json):
            print(f"Scanning {tape} in full (line + whole-frame, every frame's figures kept)...", flush=True)
            # Every frame's figures are kept beside the events (<tape>.series/):
            # a rule changed later can be checked against them without
            # reading the tape again.
            series = os.path.join(inputs, f"{tape}.series")
            shutil.rmtree(series + ".building", ignore_errors=True)
            # A progress line for every ten minutes of tape, about a dozen a pass.
            rc, _, err = run_showing_progress(
                ["python3", os.path.join(HERE, "detect_dropouts.py"), args.dv, "--lines", *ROW_BAND_ARGS,
                 "--no-view-script", "--cluster-window", str(args.cluster_window), "--progress-every", "600",
                 "--series", series + ".building", "--events-json", scan_json + ".building"])
            if rc != 0 or not os.path.exists(scan_json + ".building"):
                sys.exit(f"[ERROR] full scan failed: {err.strip()[-400:]}")
            shutil.rmtree(series, ignore_errors=True)
            if os.path.isdir(series + ".building"):
                os.replace(series + ".building", series)
            os.replace(scan_json + ".building", scan_json)    # a kept input only once complete
    covered = False                 # the whole tape has been scanned
    coverage = {"scope": "marks and notes only", "scan_events": 0, "clusters": 0, "all_events": bool(args.all_events),
                "donors": [os.path.abspath(d) for d in args.donor]}
    if os.path.exists(scan_json):
        with open(scan_json, encoding="utf-8") as fh:
            rec = json.load(fh)
        for e in rec.get("events", []):
            e["source"] = "full scan"
            events.append(e)
        clusters = rec.get("clusters") or []
        covered = True
        coverage.update(scope="full scan", scan_events=len(rec.get("events", [])), clusters=len(clusters))
        print(f"Full scan: {len(rec.get('events', []))} events, {len(clusters)} clusters")
    else:
        clusters = []
    for path in args.events:
        with open(path, encoding="utf-8") as fh:
            rec = json.load(fh)
        src = rec.get("note") or os.path.basename(path)
        # An events file can itself be a full scan ("scope": "full") or the
        # representatives of one ("scope": "representatives"): the tape was
        # scanned throughout, but the queue then shows one event per
        # cluster and the rest are not available to judge.
        if rec.get("scope") in ("full", "representatives") and not covered:
            covered = True
            coverage.update(scope="full scan" if rec["scope"] == "full" else "full scan, representatives only",
                            scan_events=len(rec.get("events", [])))
        for e in rec.get("events", []):
            e["source"] = e.get("source") or src
            e.pop("cluster", None)
            events.append(e)
        print(f"{os.path.basename(path)}: {len(rec.get('events', []))} events")
    with open(os.path.join(out_dir, "coverage.json"), "w", encoding="utf-8") as fh:
        json.dump(coverage, fh, indent=1)

    # (secs on the tape, note, where marked, secs on the capture marked);
    # a mark on another capture that cannot be found on this one is kept
    # with no time here (None) and reported, not dropped.
    marks: list[tuple[float | None, str, str, float]] = []
    capture = args.marks_capture or args.dv
    other_capture = os.path.abspath(capture) != os.path.abspath(args.dv)
    for tsv in args.marks:
        for t, note in read_marks(tsv, capture):
            if other_capture:
                loc = locate(capture, t, args.dv, fps)
                if loc is None:
                    print(f"  mark {hms(t)} on {os.path.basename(capture)}: not found on {tape} by picture")
                    marks.append((None, note, f"marked at {hms(t)} on {os.path.basename(capture)}, {MARK_UNLOCATED}", t))
                    continue
                marks.append((loc, note, f"marked at {hms(t)} on {os.path.basename(capture)}, located here by picture", t))
            else:
                marks.append((t, note, "", t))
    scans = os.path.join(out_dir, "scans")
    os.makedirs(scans, exist_ok=True)
    for t, note, where, t_marked in marks:
        if t is None:
            continue
        tag = hms(t).replace(":", "-")
        found = run_detector(args.dv, os.path.join(scans, f"mark_{tag}.json"), t - MARK_WINDOW, 2 * MARK_WINDOW)
        for e in found:
            # The mark's own finding when it sits at the marked moment;
            # anything else the window turned up is a finding near it,
            # worth listing only while nothing covers the tape as a whole.
            near = covers_mark(e, t, fps)
            if not near and covered:
                continue
            e["source"] = f"glitches.tsv {hms(t)}: {note}" if near else f"scan near the mark at {hms(t)}"
            e.pop("cluster", None)
            events.append(e)
    if marks:
        print(f"Marks: {len(marks)}")

    events = merge(events)
    total = os.path.getsize(args.dv) // cls.dv_bytes(args.dv)
    beyond = [e for e in events if int(e.get("start_frame") or round(float(e["start_secs"]) * fps)) >= total]
    if beyond:
        # An old scan of a longer file: the tail it found is not in this one.
        events = [e for e in events if e not in beyond]
        print(f"{len(beyond)} event(s) start beyond the capture's last frame ({total - 1}) and are left out: "
              + ", ".join(hms(float(e["start_secs"])) for e in beyond))
    print(f"{tape}: {len(events)} events -> {os.path.join(root, tape)}")
    if events:
        # Only the full scan's events belong to its clusters; the clusters
        # list travels with them so the classifier can pick representatives.
        ev_json = os.path.join(out_dir, "events.json")
        with open(ev_json, "w", encoding="utf-8") as fh:
            json.dump({"input": args.dv, "fps": fps, "events": events, "clusters": clusters}, fh, indent=1)
        against_dvd = []
        if args.alignment:
            declined_file = declined_path(os.path.join(
                updates, f"{pair_name(args.archive_alignment or args.alignment)}.alignment.json"))
            _, complaint = cls.load_declined(declined_file)
            if complaint:
                sys.exit(f"[ERROR] {declined_file}: {complaint}; the build will not judge without the "
                         f"record of replaced points -- fix the file, or move it aside")
            against_dvd = ["--alignment", args.alignment,
                           "--alignment-out", os.path.join(out_dir, "alignment_update.json"),
                           "--declined", declined_file]
        previous = os.path.join(root, tape, "verdicts.json")
        # The review's decisions on the tape go to the judge, which lists each
        # decided event, and every event of a cluster one was acted on in.
        decided_json = os.path.join(out_dir, "decided.json")
        with open(decided_json, "w", encoding="utf-8") as fh:
            json.dump(decisions_for_judge(root, tape), fh, indent=1)
        rc, judged, err = run_showing_progress(
            ["python3", os.path.join(HERE, "judge_dropouts.py"),
             "--events", ev_json, "--stills", out_dir, "--decided", decided_json,
             "--worklist", os.path.join(out_dir, "findings.tsv"),
             "--json", os.path.join(out_dir, "verdicts.json"),
             "--tile-width", str(args.tile_width)] + against_dvd
            # The tape's last build lends the verdicts nothing they
            # rest on has changed for (judge_dropouts --previous).
            + (["--previous", previous] if os.path.exists(previous) else [])
            + (["--include-same-picture"] if args.include_all else [])
            + (["--all-events"] if args.all_events else []))
        with open(os.path.join(out_dir, "classify.log"), "w", encoding="utf-8") as fh:
            fh.write(judged + err)
        if rc != 0:
            sys.exit(f"[ERROR] classifier failed; see {out_dir}/classify.log")
        if args.alignment:
            record_alignment_used(os.path.join(out_dir, "verdicts.json"), args.archive_alignment or args.alignment)
        for line in judged.splitlines():
            if line.startswith(("Summary", "Alignment", "  #", "Dense", "Reused")):
                print("  " + line)
        # What went wrong without stopping the judge -- a still not drawn, a
        # frame not worked out -- is said on its stderr, shown as it came and
        # kept in classify.log; the build lists it again here, beside the
        # summary, so it is not lost among the progress lines above.
        for line in err.splitlines():
            if "[WARN]" in line or "[ERROR]" in line:
                print("  " + line.strip())
        # The rest of the build maps by the model the events were judged
        # against: the archive's alignment with this run's break-anchor
        # points, when the classifier found any to add.
        staged = os.path.join(out_dir, "alignment_update.json")
        if os.path.exists(staged):
            with open(staged, encoding="utf-8") as fh:
                alignment = json.load(fh)
    # Another capture of the same tape may already be clean where this one
    # is not: then the answer to a DV-only event is a splice, not a recapture.
    # Every finding gets the donor's stills, whatever its verdict: the other
    # playback is worth a look at any moment, but it decides only a DV-only
    # recapture or minor event, the one the DVD did not settle.
    findings = os.path.join(out_dir, "findings.tsv")
    if args.donor and events and os.path.exists(findings):
        verdicts_path = os.path.join(out_dir, "verdicts.json")
        with open(verdicts_path, encoding="utf-8") as fh:
            verdicts = json.load(fh)
        by_index = {r["index"]: r for r in verdicts["results"]}
        with open(findings, encoding="utf-8") as fh:
            head = [l for l in fh if l.startswith("#")]
            fh.seek(0)
            body = [l for l in fh if not l.startswith("#")]
        table = list(csv.DictReader(body, delimiter="\t"))
        spliced = agreed = uncertain = shown = lent = 0
        # The last build's donor results are lent to the events nothing they
        # rest on has changed for: the event, the DV and donor files, the
        # frame shown, the code, and what the judge proposed -- none of it
        # the DVD alignment, which a blink changes. A lent result keeps its
        # stills, their banner repainted; anything else is examined afresh.
        last = lent_donors(os.path.join(root, tape))
        given = {"dv": cls.media_id(args.dv), "donors": [cls.media_id(x) for x in args.donor],
                 "starts": [args.donor_start.get(x, 0.0) for x in args.donor],
                 "code": donor_code_hash(), "fps": fps, "tile": args.tile_width}
        for row in table:
            r = by_index.get(int(row["index"]))
            # The donor's file and moment, for a blink against it.
            row["donor"] = row["donor_file"] = row["donor_time"] = ""
            if not r:
                continue
            # A top-line (minor) event is not worth a splice; its donor is
            # still reported. The result record carries the event's frames.
            decides = r["verdict"] in ("DV only", cls.NOT_COMPARED) and row["action"] in ("recapture", "minor")
            damaged = damaged_rows(row, r)
            # The DV frame shown large is the one the finding's own still
            # shows, so every view of the finding -- and its blinks -- is
            # of the same frame.
            hero = int(row["shown_frame"]) if (row.get("shown_frame") or "").isdigit() else None
            key = dict(given, hero=hero, damaged=list(damaged) if damaged else None, decides=decides,
                       action=row["action"], keep=(r.get("scene_kept") or {}).get("frame"))
            old = last.get(donor_event(r))
            why: dict[str, str] = {}
            if old is not None and old.get("key") == json.loads(json.dumps(key)):
                d = kept_donor(old.get("d"))
                why = dict(old.get("why") or {})
            else:
                old = None
                d = donor_check(args.dv, args.donor, r, fps, os.path.join(out_dir, "scans"),
                                starts=args.donor_start, notes=why)
            r["donor_reuse"] = {"key": key, "d": d, "why": why, "stills": []}
            if d is None:
                row["donor"] = donor_absence(args.donor, why)
                r["donor"] = row["donor"]
                continue
            name = tape_of(d["donor"])
            n, f0 = int(r["frame_count"]), int(r["start_frame"])
            row["donor_file"], row["donor_time"] = d["donor"], hms(d["donor_secs"])
            kind, banner, note, heading = donor_outcome(row, r, d, decides, args.dv)
            spliced += kind == "spliced"
            agreed += kind == "agreed"
            uncertain += kind == "uncertain"
            shown += kind == "shown"
            # The event beside the donor's frames, in place of the DVD's.
            title = [f"DV  {os.path.basename(args.dv)}     DONOR  {os.path.basename(d['donor'])}",
                     f"#{row['index']}  {row['type']}  DV {hms(float(r['dv_secs']))} (frame {f0}), "
                     f"donor {hms(d['donor_secs'])} (frame {round(d['donor_secs'] * fps)})  --  {heading}",
                     r["dv"], row["donor"]]
            stills = []
            if old is not None:
                lent += 1
                stills = cls.copy_stills([os.path.join(old["dir"], x) for x in old.get("stills") or []],
                                         out_dir, banner, note)
                scan = f"{tape_of(d['donor'])}.donor_{cls.hms(d['donor_secs']).replace(':', '-')}.json"
                if os.path.isfile(os.path.join(old["dir"], "scans", scan)):
                    os.makedirs(os.path.join(out_dir, "scans"), exist_ok=True)
                    shutil.copy2(os.path.join(old["dir"], "scans", scan), os.path.join(out_dir, "scans", scan))
            if not stills:
                stills = cls.write_stills(out_dir, int(row["index"]), row["type"] + "_donor", args.dv, d["donor"],
                                          float(r["dv_secs"]), d["donor_secs"], fps, 0.0, n, damaged, title,
                                          banner=banner, banner_note=note, tile_width=args.tile_width,
                                          other="DONOR", keep_frame=(r.get("scene_kept") or {}).get("frame"),
                                          hero_frame=hero)
            r["donor_reuse"]["stills"] = [os.path.basename(x) for x in stills]
            # The event's own stills were drawn before the donor decided
            # its action: their banners follow the findings.
            if decides:
                repaint_banners(out_dir, row, r, banner, note)
            rel = [os.path.relpath(p, out_dir) for p in stills]
            row["stills"] = ";".join([row["stills"]] + rel).strip(";")
            r["action"], r["command"], r["donor"] = row["action"], row["command"], row["donor"]
            r["stills"] = list(r.get("stills", [])) + rel
        cols = [c for c in (list(table[0].keys()) if table else []) if c != "donor"]
        if table:
            cols.insert(cols.index("source") + 1, "donor")
        with open(findings, "w", encoding="utf-8") as fh:
            fh.writelines(head)
            fh.write("\t".join(cols) + "\n")
            for row in table:
                fh.write("\t".join(row.get(c, "") for c in cols) + "\n")
        with open(verdicts_path, "w", encoding="utf-8") as fh:
            json.dump(verdicts, fh, indent=2)
            fh.write("\n")
        print(f"Donor:     {spliced} DV-only event(s) with a clean moment in another capture (splice candidates)"
              + (f"; {agreed} damaged on the same frame in both captures (treated as the tape's)" if agreed else "")
              + (f"; {uncertain} whose donor frames could not be pinned by picture (still recaptures)" if uncertain else "")
              + (f"; {shown} other finding(s) shown beside the donor" if shown else "")
              + (f"; {lent} lent by the last build, nothing they rest on changed" if lent else ""))
    # A mark the detector answered needs nothing more: the event's own still
    # shows the moment with a verdict. A mark with nothing detected on its
    # frame (covers_mark) is the finding: the detector missed something you
    # saw, or what you saw was not a dropout. It gets a MISSED still and a row.
    dvd_t0 = cls.probe_start_time(dvd) if dvd else 0.0
    missed, dvd_only = [], []
    width = (args.tile_width + 8) * cls.STRIP_TILES - 8
    for t, note, where, t_marked in marks:
        if t is not None and any(covers_mark(e, t, fps) for e in events):
            continue
        if t is not None and dvd_only_note(note):
            dvd_only.append((t, note))        # nothing on the DV is what the note says
            continue
        cap_name = os.path.basename(capture)
        # What the DVD has near the mark: a note may record a defect seen on
        # the DVD ("glitch on DVD, none on DV"), and the DVD's own events
        # within DVD_NEAR of the mapped moment answer it. The first one is
        # shown as a row of its own.
        dvd_hits, dvd_row = [], []
        d_mapped = None
        if t is not None and dvd:
            d_mapped = t + sign * cls.offset_for_dv(alignment, sign, t)
            tag = hms(t).replace(":", "-")
            found = run_detector(dvd, os.path.join(scans, f"dvd_near_mark_{tag}.json"),
                                 d_mapped - MARK_WINDOW, 2 * MARK_WINDOW)
            dvd_hits = sorted((e for e in found
                               if float(e["start_secs"]) - DVD_NEAR <= d_mapped <= float(e["end_secs"]) + DVD_NEAR),
                              key=lambda e: abs(float(e["start_secs"]) - d_mapped))
            if dvd_hits:
                e = dvd_hits[0]
                dvd_row = [("DVD EVENT", dvd, float(e["start_secs"]), False, dvd_t0)]
        dvd_note = ("; the DVD has " + ", ".join(
            f"{e['type']} at {hms(float(e['start_secs']))} ({e.get('frame_count', 1)} frame(s), "
            f"{float(e['start_secs']) - d_mapped:+.2f} s from the mapped moment)" for e in dvd_hits[:3])
            if dvd_hits else ("; nothing detected on the DVD within %g s of the mapped moment" % DVD_NEAR
                              if d_mapped is not None else ""))
        if t is None:
            # Not found on this capture: only the frames you marked can be
            # shown, and the row says the moment was never scanned here.
            stem = f"{tape}_{hms(t_marked).replace(':', '-')}-on-{tape_of(capture)}_missed"
            title = [f"DV  {cap_name}     (not found on {tape}.dv by picture; the DVD moment is unknown)",
                     f"MISSED  DV {hms(t_marked)} (frame {round(t_marked * fps)}) on {cap_name}",
                     f"You recorded: \"{note}\"",
                     f"This moment could not be located on {tape}.dv, so nothing was scanned for it here. "
                     f"The marked frame (outlined) and two either side, from the capture you marked on."]
            sources = [("SEEN", capture, t_marked, True, 0.0)]
            note_banner = "marked by hand, not located on this capture: the frames you marked on"
            d0 = None
        elif other_capture and not dvd:
            d0 = None
            stem = f"{tape}_{hms(t).replace(':', '-')}_missed"
            title = [f"SEEN on {cap_name}     SCANNED {tape}.dv",
                     f"MISSED  marked at {hms(t_marked)} on {cap_name}; on {tape}.dv this moment is {hms(t)} "
                     f"(frame {round(t * fps)})",
                     f"You recorded: \"{note}\"",
                     f"Nothing detected on {tape}.dv on the marked frame. Top row: the frames you marked on, the marked frame "
                     f"outlined -- what you saw. Bottom row: {tape}.dv, the capture that was scanned. A glitch on the top "
                     f"row alone is that playback's own; one on the bottom row too is a detector miss."]
            sources = [("SEEN", capture, t_marked, True, 0.0), ("SCANNED", args.dv, t, True, 0.0)]
            note_banner = "marked on another capture, nothing detected here: compare the two rows"
        elif not dvd:
            d0 = None
            stem = f"{tape}_{hms(t).replace(':', '-')}_missed"
            title = [f"DV  {os.path.basename(args.dv)}",
                     f"MISSED  DV {hms(t)} (frame {round(t * fps)})",
                     f"You recorded: \"{note}\"",
                     "Nothing detected on the marked frame. The marked DV frame (outlined) and two either side: if what you "
                     "recorded is on one of them, the detector missed it; if not, the note is in question"]
            sources = [("DV", args.dv, t, True, 0.0)]
            note_banner = "marked by hand, nothing detected: is what you recorded on the outlined frame?"
        elif other_capture:
            # What you saw is on the capture you marked; what was scanned is
            # this one. Both are shown, over the DVD, and the caption says
            # which is which: a glitch on the first row only is that
            # playback's own, not a detector miss.
            d0 = t + sign * cls.offset_for_dv(alignment, sign, t)
            stem = f"{tape}_{hms(t).replace(':', '-')}_missed"
            title = [f"SEEN on {cap_name}     SCANNED {tape}.dv     DVD {os.path.basename(dvd)}",
                     f"MISSED  marked at {hms(t_marked)} on {cap_name}; on {tape}.dv this moment is {hms(t)} "
                     f"(frame {round(t * fps)}), DVD {hms(d0)}",
                     f"You recorded: \"{note}\"",
                     f"Nothing detected on {tape}.dv on the marked frame. Top row: the frames you marked on, the marked frame "
                     f"outlined -- what you saw. Middle row: {tape}.dv, the capture that was scanned. A glitch on the top "
                     f"row alone is that playback's own; one on the middle row too is a detector miss."]
            sources = [("SEEN", capture, t_marked, True, 0.0), ("SCANNED", args.dv, t, True, 0.0),
                       ("DVD", dvd, d0, False, dvd_t0)] + dvd_row
            title[3] += dvd_note
            note_banner = "marked on another capture, nothing detected here: compare the two DV rows"
        else:
            d0 = t + sign * cls.offset_for_dv(alignment, sign, t)
            stem = f"{tape}_{hms(t).replace(':', '-')}_missed"
            title = [f"DV  {os.path.basename(args.dv)}     DVD  {os.path.basename(dvd)}",
                     f"MISSED  DV {hms(t)} (frame {round(t * fps)}), DVD {hms(d0)}",
                     f"You recorded: \"{note}\"",
                     "Nothing detected on the marked frame. The marked DV frame (outlined) and two either side: if what you "
                     "recorded is on one of them, the detector missed it; if not, the note or the alignment is in question"]
            sources = [("DV", args.dv, t, True, 0.0), ("DVD", dvd, d0, False, dvd_t0)] + dvd_row
            title[3] += dvd_note
            if dvd_hits:
                title.append("Bottom row: the DVD's own event nearest the mapped moment, its first frame outlined")
            note_banner = "marked by hand, nothing detected on the DV: is what you recorded on the outlined frame?"
        stills = cls.write_mark_still(out_dir, stem, sources, title, "missed", note_banner, width=width)
        # A mark gets the other capture's view too, as every finding does.
        donor_note, donor_at = "", ("", "")
        if args.donor and t is not None:
            why = {}
            d = donor_check(args.dv, args.donor, {"start_frame": round(t * fps), "frame_count": 1, "dv_secs": t},
                            fps, scans, starts=args.donor_start, notes=why)
            if d is None:
                donor_note = donor_absence(args.donor, why)
            else:
                state, donor_note, heading = donor_state(d)
                donor_at = (d["donor"], hms(d["donor_secs"]))
                dtitle = [f"DV  {os.path.basename(args.dv)}     DONOR  {os.path.basename(d['donor'])}",
                          f"MISSED  DV {hms(t)} (frame {round(t * fps)}), donor {hms(d['donor_secs'])} "
                          f"(frame {round(d['donor_secs'] * fps)})  --  {heading}",
                          f"You recorded: \"{note}\"", donor_note]
                stills = stills + cls.write_stills(out_dir, 0, "missed_donor", args.dv, d["donor"], t, d["donor_secs"],
                                                   fps, 0.0, 1, None, dtitle, banner="missed",
                                                   banner_note=f"marked by hand; the other capture, {tape_of(d['donor'])}, "
                                                               f"is {state}",
                                                   tile_width=args.tile_width, other="DONOR")
        missed.append((t if t is not None else t_marked, d0, note,
                       "; ".join(x for x in (where, dvd_note.lstrip("; ")) if x), stills, donor_note, donor_at))
    if missed:
        if not os.path.exists(findings):
            with open(findings, "w", encoding="utf-8") as fh:
                fh.write("index\taction\tverdict\treview\tdv_time\tdv_frame\tframes\ttype\tfield\trows\tseverity"
                         "\tdvd_time\tsource\tcommand\tstills\n")
        with open(findings, encoding="utf-8") as fh:
            header = next(l for l in fh if l.startswith("index")).rstrip("\n").split("\t")
        with open(findings, "a", encoding="utf-8") as fh:
            for t, d0, note, where, stills, donor_note, (donor_file, donor_time) in missed:
                rel = ";".join(os.path.relpath(p, out_dir) for p in stills)
                row = {"index": "0", "action": "missed", "dv_time": hms(t), "dv_frame": str(round(t * fps)),
                       "frames": "1", "type": "mark", "severity": "0", "dvd_time": hms(d0) if d0 is not None else "",
                       "source": f"glitches.tsv {hms(t)}: \"{note}\"{' (' + where + ')' if where else ''}", "stills": rel,
                       "donor": donor_note, "donor_file": donor_file, "donor_time": donor_time}
                fh.write("\t".join(row.get(c, "") for c in header) + "\n")
        print(f"Missed:    {len(missed)} mark(s) with nothing detected on the marked frame")
    if dvd_only:
        print(f"DVD only:  {len(dvd_only)} mark(s) noting a glitch on the DVD alone, nothing detected on the DV "
              f"there, as noted: " + "; ".join(f"{hms(t)} \"{note}\"" for t, note in dvd_only))
    n = link_recaptures(out_dir)
    if n:
        print(f"Recapture: {n} still(s) linked in {tape}/recapture/")
    if link_timeline(out_dir):
        print(f"Timeline:  {len(os.listdir(os.path.join(out_dir, 'timeline')))} still(s), one per event in order, "
              f"in {tape}/timeline/")


if __name__ == "__main__":
    raise SystemExit(main())
