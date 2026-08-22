#!/usr/bin/env python3
"""
decide_dropouts_gui.py - Decide the dropout findings in the browser, one
    still at a time, and record the decisions in REVIEW_PLAN.md.

REVIEW_PLAN.md lists every event of every tape with the same boxes --
splice, recapture, repair, ignore, misaligned -- and a note line. Deciding
them there means switching between a text file and an image viewer for
each of a thousand stills. This serves the same items as a page: the
event's frame, DV beside DVD, fills the width of the window at its 4:3
display aspect -- cut from the frames still, whose strips of frames around
the event and magnified rows are a click away -- and the boxes, the note
and the controls sit in one strip below it. Every change is written into
REVIEW_PLAN.md (and RECAPTURE_PLAN.md, where the event is listed there too)
as it is made, in the same lines a text editor would change. The plan stays
the record, except that a splice, recapture or repair -- a defect confirmed
by eye -- is also kept in confirmed_defects.tsv at the tree's root, so that
no rebuild can lose it (build_dropout_findings.py). Fit or full size is kept across findings
and reloads.

The stills decide how bad a defect is and what to do about it. Whether the
DV and DVD rows are the same moment is not settled by a still: on a tape
with a DVD transfer, "blink this moment" (key b) makes a blink comparison
there (blink_align.py's), in the same browser tab. Its Save Offset installs
the reading into the pair's working alignment at once, as a walk does, and
writes what it showed onto the finding: the DVD frame confirmed, which
clears `misaligned`, or the alignment corrected, which ticks it -- the tape
is then due a rebuild before its verdicts can be trusted. The page comes
back to the finding and says which. `misaligned` ticked by hand marks the
moment for a later blink walk (blink_align.py --repairs) instead.

The plan is regenerated first (as `build_dropout_findings.py --write-plans`
does, keeping every mark and note), so the page and the file list the same
events.

Usage:
    decide_dropouts_gui.py [--root TREE] [--tape TAPE] [--port N] [--no-open]

Everything on the page is done with the mouse: click a box, type the note,
click previous/next under the boxes (first goes back to the start of the
list, next undecided to the next finding not yet decided), the view buttons (side by side, frames
around, rows) and the zoom buttons (fit, 2x, 4x; the one on is
filled in), click the picture to zoom in where it was clicked and again to
fit, click "blink this moment". Keyboard shortcuts do the same for speed:
left/right (or j/k) the previous/next event, Home the first, u the next
undecided, 1-9 the boxes in order, n the
note, Esc back from the note, s the next view, z the next zoom, b blink the
moment. Ctrl-C in the terminal stops it.
"""
from __future__ import annotations

import argparse
import contextlib
import functools
import html
import io
import json
import os
import re
import shutil
import subprocess
import sys
import threading
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_dropout_findings as rev                  # noqa: E402
import blink_align as blk                              # noqa: E402

__version__ = "1.0.0"
PLAN = "REVIEW_PLAN.md"
GUI_BLINKS = "gui"                  # the GUI's blinks, under the tree's blinks/ folder
# The page remembers where you were, and your view and zoom, in the browser,
# which keeps that per address -- port included: the same port every time
# is what lets a restart come back to where you left off.
DEFAULT_PORT = 38471
DONOR_BLINKS = "donor_blinks"       # the GUI's blinks against a donor capture, at the tree's root
BLINK_FRAMES = 60                   # frames a blink shows at least (blink_align's default)
STILL_ORDER = [("_donor_rows.png", "donor rows"), ("_donor.png", "donor"), ("_rows.png", "rows"),
               ("_missed.png", "missed")]
STILL_GAP = 0x60                    # the grey between the tiles of a still (judge_dropouts.write_stills)
PAIR_GAP = 12                       # pixels between the two pictures of a pair, as served
DAR = 4 / 3                         # the picture's display aspect: Hi8, DV and DVD are 4:3


def still_kind(name: str) -> str:
    return next((label for suffix, label in STILL_ORDER if name.endswith(suffix)), "frames")


def still_layout(im) -> tuple[list[tuple[int, int]], int, int, list[int]] | None:
    """Where the parts of a frames still are (judge_dropouts.write_stills):
    seven tiles across, the event's frame large -- DV beside DVD (or
    donor), or the DV alone and centred -- above a strip of frames for
    each transfer. (the large pictures' top-left corners, their width,
    their height, the strips' tops), found only where the grey between
    the tiles is where that layout puts it; None for any other still."""
    width, height = im.size
    tile = (width + 8) // 7 - 8                  # a strip tile's width
    strip = tile * 2 // 3                        # and height
    hero_w = (width - 8) // 4 * 2
    hero_h = hero_w * 2 // 3
    grey = im.convert("L")

    def is_gap(x, y):
        return 0 <= x < width and 0 <= y < height and abs(grey.getpixel((x, y)) - STILL_GAP) <= 2
    # DV over DVD (or donor): two strips below the pair.
    y = height - (hero_h + 8 + strip + 8 + strip)
    if y > 0 and all(is_gap(hero_w + 3, y + k) for k in (4, hero_h // 2, hero_h - 4)) \
            and is_gap(10, y + hero_h + 3):
        return [(0, y), (hero_w + 8, y)], hero_w, hero_h, [y + hero_h + 8, y + hero_h + 8 + strip + 8]
    # The DV alone: one strip below, the picture centred.
    y = height - (hero_h + 8 + strip)
    x = (width - hero_w) // 2
    if y > 0 and is_gap(10, y + hero_h + 3) and not is_gap(x + hero_w // 2, y + hero_h // 2):
        return [(x, y)], hero_w, hero_h, [y + hero_h + 8]
    return None


def side_by_side(pictures: list, gap: int) -> bytes:
    """Rows of pictures, each row side by side, `gap` pixels apart and between
    rows, on dark grey, as PNG."""
    from PIL import Image
    w, h = pictures[0][0].size
    across = max(len(row) for row in pictures)
    out = Image.new("RGB", (across * w + (across - 1) * gap, len(pictures) * h + (len(pictures) - 1) * gap),
                    (32, 32, 32))
    for r, row in enumerate(pictures):
        left = (out.width - (len(row) * w + (len(row) - 1) * gap)) // 2
        for n, picture in enumerate(row):
            out.paste(picture, (left + n * (w + gap), r * (h + gap)))
    buf = io.BytesIO()
    out.save(buf, "PNG")
    return buf.getvalue()


def open_still(path: str):
    from PIL import Image
    try:
        im = Image.open(path)
        im.load()
    except OSError:
        return None
    return im


@functools.lru_cache(maxsize=48)
def pair_png(path: str, mtime: float) -> bytes | None:
    """The large pair at the top of a frames still -- the event's frame, DV
    beside DVD (or donor), or the DV alone for a tape with none -- cut out of
    it, each picture at its 4:3 display aspect (the still draws them 3:2,
    the DV's 720x480 grid), side by side: the part of the still the decision
    rests on, to be shown as large as the screen allows. None where the still
    is not a frames still (still_layout), and the whole still is shown.
    `mtime` makes a rebuilt still a new entry."""
    from PIL import Image
    im = open_still(path)
    layout = still_layout(im) if im is not None else None
    if not layout:
        return None
    corners, hero_w, hero_h, _ = layout
    shown_w = round(hero_h * DAR)
    return side_by_side([[im.crop((x, y, x + hero_w, y + hero_h)).convert("RGB").resize((shown_w, hero_h), Image.LANCZOS)
                          for x, y in corners]], PAIR_GAP)


@functools.lru_cache(maxsize=48)
def neighbours_png(path: str, mtime: float) -> bytes | None:
    """The frames around the event under the still's heading -- the action
    banner and the notes on what to look for -- without the large pair:
    each strip of a frames still (the DV's, over the DVD's or donor's) cut
    into its tiles, each tile at 4:3, the rows kept one over the other so a
    column is one moment, scaled to the heading's width. A strip holds up
    to seven tiles, fewer centred on the grey. None where the still is not
    a frames still."""
    from PIL import Image
    im = open_still(path)
    layout = still_layout(im) if im is not None else None
    if not layout:
        return None
    width = im.width
    tile = (width + 8) // 7 - 8
    strip = tile * 2 // 3
    grey = im.convert("L")

    def is_gap(x, y):
        return 0 <= x < width and abs(grey.getpixel((x, y)) - STILL_GAP) <= 2
    rows = []
    for top in layout[3]:
        # The widest strip whose grey bars are all where they would be.
        for n in range(7, 0, -1):
            left = (width - (n * (tile + 8) - 8)) // 2
            if all(is_gap(left + k * (tile + 8) + tile + 3, top + d)
                   for k in range(n - 1) for d in (4, strip // 2, strip - 4)):
                break
        rows.append([im.crop((left + k * (tile + 8), top, left + k * (tile + 8) + tile, top + strip))
                     .convert("RGB").resize((round(strip * DAR), strip), Image.LANCZOS) for k in range(n)])
    grid = Image.open(io.BytesIO(side_by_side(rows, PAIR_GAP)))
    grid = grid.resize((width, round(grid.height * width / grid.width)), Image.LANCZOS)
    heading = im.crop((0, 0, width, layout[0][0][1])).convert("RGB")
    return stacked([heading, grid])


def stacked(parts: list) -> bytes:
    """Pictures one over the other, PAIR_GAP apart on dark grey, as PNG."""
    from PIL import Image
    out = Image.new("RGB", (max(p.width for p in parts), sum(p.height for p in parts) + PAIR_GAP * (len(parts) - 1)),
                    (32, 32, 32))
    y = 0
    for p in parts:
        out.paste(p, ((out.width - p.width) // 2, y))
        y += p.height + PAIR_GAP
    buf = io.BytesIO()
    out.save(buf, "PNG")
    return buf.getvalue()


@functools.lru_cache(maxsize=48)
def rows_png(path: str, mtime: float) -> bytes | None:
    """A magnified-rows still with only the action banner of its heading (or
    none, where it has none):
    the notes under the banner are on the frames around, and the rows are
    tall enough without them. The heading ends where the tiles begin: the
    tiles are stacked with a grey bar under each, the event frames' picture
    tiles all one height, so the first bar less that height is the
    heading's end -- taken only where it is a whole number of the heading's
    text lines (judge_dropouts.title_png), else None and the still is shown
    whole."""
    import numpy as np
    im = open_still(path)
    if im is None:
        return None
    a = np.asarray(im.convert("RGB")).astype(int)
    bar = (np.abs(a - STILL_GAP).max(axis=2) <= 2).all(axis=1)
    ys = np.flatnonzero(bar)
    starts = [int(y) for y in ys if y == 0 or not bar[y - 1]]
    ends = [int(y) for y in ys if y + 1 == len(bar) or not bar[y + 1]]
    between = [starts[k + 1] - ends[k] - 1 for k in range(len(starts) - 1)]
    if not between:
        return None
    tile = max(set(between), key=between.count)
    end = starts[0] - tile
    # With a banner the heading is its band and the text lines; without
    # one, the text lines alone (a banner's height is no whole number of them).
    band = next((b for b in (rev.cls.BANNER_HEIGHT, 0) if end > b + 14 and (end - b - 14) % 26 == 0), None)
    if band is None:
        return None
    rgb = im.convert("RGB")
    return stacked(([rgb.crop((0, 0, im.width, band))] if band else []) + [rgb.crop((0, end, im.width, im.height))])


def item_details(r: dict) -> list[str]:
    """What the plan says under the item, besides its boxes."""
    out = []
    if r.get("verdict"):
        out.append(f"verdict: {r['verdict']}" + (f"; DVD {r['dvd_time']}" if r.get("dvd_time") else ""))
    if r.get("verdict") == "misaligned":
        out.append("the comparison could not tell the DVD row is the same moment: blink it before deciding "
                   "(blink this moment); a rebuild then gives it a verdict")
    if r["action"] == "recapture":
        out.append(rev.repair_if_recapture_fails(r))
    if r.get("donor"):
        out.append(f"donor: {r['donor']}")
    if r.get("source"):
        out.append(f"found by: {r['source']}")
    return out


def items(root: str, tape: str = "", blinkable: set[str] = frozenset()) -> list[dict]:
    """Every event of the findings tree, tape by tape in the order they occur,
    with its boxes, its stills, the decision REVIEW_PLAN.md holds, and
    whether it can be blinked here (its tape is in `blinkable`: it has a DVD
    transfer and an alignment)."""
    decided = rev.plan_decisions(os.path.join(root, PLAN))
    rows = rev.listed_rows(root)
    changed = rev.proposal_changes(root, rows)

    def when(r):
        try:
            return (r["tape"], int(r.get("dv_frame") or 0), int(r.get("index") or 0))
        except ValueError:
            return (r["tape"], 0, 0)
    out = []
    for r in sorted(rows, key=when):
        if tape and tape not in (r["tape"], rev.short_tape(r["tape"])):
            continue
        key = rev.item_key(r)
        dec = decided.get(key)
        boxes = rev.decide_actions(r)
        marks = set(dec.marks) if dec else set()
        if "agree" in marks and rev.proposed_box(r) in boxes:
            marks.add(rev.proposed_box(r))
        stills = [p for p in r.get("stills", "").split(";") if p]
        main = rev.main_still(r)
        stills.sort(key=lambda p: (p != main, [x for _, x in STILL_ORDER].index(still_kind(p))
                                   if still_kind(p) != "frames" else -1))
        # The pair first, cut from the frames still, as large as the screen
        # allows; then the frames around the event under the still's
        # heading, cut from the same still; then the magnified rows under
        # the action banner. Each view of a donor follows the same view of
        # the DVD.
        def views(p):
            donor = "donor " if still_kind(p) == "donor" else ""
            if still_kind(p) in ("frames", "donor"):
                return [(0, f"{donor}side by side", "pair"), (1, f"{donor}frames around", "frames")]
            return [(2, still_kind(p), "rows" if still_kind(p) in ("rows", "donor rows") else "still")]
        shown = [{"label": label, "url": f"/{route}/{r['tape']}/{p}"}
                 for _, label, route, p in sorted(((n, label, route, p) for p in stills for n, label, route in views(p)),
                                                  key=lambda v: (v[0], v[1].startswith("donor")))]
        out.append({
            "key": key, "tape": r["tape"], "short": rev.short_tape(r["tape"]), "time": r["dv_time"],
            "action": r["action"], "label": rev.ACTION_LABELS.get(r["action"], r["action"].upper()),
            "what": key.split("  ", 2)[-1] if r["action"] != "missed" else "marked moment",
            "boxes": list(boxes), "marks": [b for b in boxes if b in marks], "proposed": rev.proposed_box(r),
            "note": dec.note if dec else "",
            "details": item_details(r) + ([f"decided when it proposed {changed[key]['was'].upper()}"
                                           + (f" ({changed[key]['verdict']})" if changed[key]["verdict"] else "")
                                           + f"; it now proposes {r['action'].upper()} -- decide it again"]
                                          if key in changed and dec else []),
            "changed": bool(key in changed and dec),
            "blinkable": r["tape"] in blinkable and r["action"] != "missed",
            "donor_blink": bool(r.get("donor_file") and r.get("donor_time")),
            "stills": shown, "compared": r.get("verdict") != rev.cls.NOT_COMPARED,
        })
    return out


def save(root: str, key: str, marks: list[str], note: str) -> None:
    """Write one decision into REVIEW_PLAN.md, and into RECAPTURE_PLAN.md
    where the event is listed there too, so neither plan has to wait for a
    regeneration to agree."""
    dec = rev.Decision(tuple(marks), " ".join(str(note).split()))
    if not rev.set_decision(os.path.join(root, PLAN), key, dec):
        raise KeyError(f"{key} is not in {PLAN}; regenerate it (build_dropout_findings.py --write-plans) and reload")
    rev.set_decision(os.path.join(root, "RECAPTURE_PLAN.md"), key, dec)
    rev.confirm_decision(root, key, dec)
    # Kept on the proposal it was made on, at once: deciding a finding again
    # answers a change in what it proposes.
    rev.note_decision(root, key, dec)


def find_row(root: str, key: str) -> dict:
    """The findings row a plan item is for."""
    row = next((r for r in rev.plan_rows(root) if rev.item_key(r) == key), None)
    if row is None:
        raise KeyError(f"{key} is not among the findings; regenerate the plan and reload")
    return row


def blink_dir(root: str, donor: bool = False) -> str:
    """Where the GUI's blinks are made: against the DVD in the tree's
    blinks/ folder, where their saves are installed into the alignment;
    against a donor in donor_blinks/, apart, which nothing installs from --
    a donor blink checks where the build placed the donor, not the DVD."""
    return os.path.join(root, DONOR_BLINKS) if donor else os.path.join(root, rev.BLINKS_DIR, GUI_BLINKS)


REGIONS_LOCK = threading.Lock()     # one writer at a time for the GUI blinks' regions.tsv


def donor_pair(root: str, row: dict) -> blk.Pair:
    """The DV beside its donor capture as a blink pair: the DV on the left,
    the donor on the right, the offset the build placed the donor's moment
    at (left - right, as blink_compare writes it) held across the blink."""
    if not row.get("donor_file") or not row.get("donor_time"):
        raise KeyError(f"{row['tape']} {row['dv_time']}: no donor moment to blink against")
    with open(os.path.join(root, row["tape"], "verdicts.json"), encoding="utf-8") as fh:
        dv = json.load(fh)["dv"]
    fps, duration = blk.dv_standard(dv)
    t_dv, t_donor = blk.parse_time(row["dv_time"]), blk.parse_time(row["donor_time"])
    doc = {"left_file": dv, "right_file": row["donor_file"],
           "left_label": "DV " + os.path.basename(dv), "right_label": "DONOR " + os.path.basename(row["donor_file"]),
           "offset": round(t_dv - t_donor, 6)}
    return blk.Pair("donor", row["tape"], "", "", doc, doc, fps, duration)


def make_blink(root: str, key: str, pairs: dict, donor: bool = False) -> str:
    """Make a blink comparison at a finding's own moment. Against the DVD:
    with the working alignment's offset, in the tree's blinks/gui/ folder,
    recorded in its regions.tsv with the plan item it was made for -- which
    is how the install writes the result onto the finding
    (blink_align.record_on_plan). Against the donor (`donor`): at the
    moment the build placed in the donor capture, in donor_blinks/, with
    what the save is measured against (donor.json). Returns the blink's
    folder name."""
    row = find_row(root, key)
    if donor:
        pair = donor_pair(root, row)
    else:
        pair = pairs.get(row["tape"])
        if pair is None:
            raise KeyError(f"{row['tape']} has no DVD transfer to blink against")
    region = blk.spot(pair, blk.finding_moment(pair, row), BLINK_FRAMES)
    region = region._replace(note=f"from the decisions page: {key.split('  ', 2)[-1]}"
                                  + (f"; {region.note}" if region.note else ""))
    out = blink_dir(root, donor)
    os.makedirs(out, exist_ok=True)
    # The name is claimed before the slow extraction, by a marker beside the
    # folder that only one request can create (O_EXCL): two requests at once
    # cannot both have it. blink_compare.sh makes the folder itself and
    # refuses one that exists.
    base = f"{row['tape']}_{'donor' if donor else 'repair'}_{blk.hms(region.dv_secs).replace(':', '-')}"
    name, n = base, 1
    while True:
        claim = os.path.join(out, f".{name}.claim")
        if not os.path.exists(os.path.join(out, name)):
            try:
                os.close(os.open(claim, os.O_CREAT | os.O_EXCL | os.O_WRONLY))
                if not os.path.exists(os.path.join(out, name)):
                    break
                os.remove(claim)                      # made by another between the two looks
            except FileExistsError:
                pass
        n += 1
        name = f"{base}_{n}"
    try:
        r = blk.blink(pair, region, os.path.join(out, name), blk.strip_frames(region, BLINK_FRAMES))
        if r.returncode != 0 or not os.path.isfile(os.path.join(out, name, "index.html")):
            shutil.rmtree(os.path.join(out, name), ignore_errors=True)
            raise ValueError("the blink could not be made: "
                             + (((r.stderr or r.stdout).strip().splitlines() or ["no output"])[-1]))
    finally:
        os.remove(claim)
    if donor:
        with open(os.path.join(out, name, "donor.json"), "w", encoding="utf-8") as fh:
            json.dump({"key": key, "dv_secs": region.dv_secs, "offset": region.new_offset, "fps": pair.fps,
                       "donor": row["donor_file"], "donor_time": row["donor_time"]}, fh, indent=2)
            fh.write("\n")
        return name
    with REGIONS_LOCK:
        tsv = os.path.join(out, "regions.tsv")
        new = not os.path.exists(tsv)
        with open(tsv, "a", encoding="utf-8") as fh:
            if new:
                fh.write(blk.REGIONS_HEADER)
            fh.write(blk.regions_row(pair, 1, region, name, key))
    return name


def install_blink(root: str, name: str, data: dict) -> str:
    """A Save Offset from a GUI blink: kept in its folder and installed at
    once, as a walk installs a tape's saves -- a blink decides the point it
    was placed at, and its result is written onto its finding. Returns what
    to say on the finding's page: the install's own report, and the rebuild
    the tape needs when the alignment changed."""
    if data.get("aligned_by") != "blink_compare.sh":
        raise ValueError("not a blink_compare save")
    folder = os.path.join(blink_dir(root), name)
    if not re.fullmatch(r"[\w.&+-]+", name) or not os.path.isdir(folder):
        raise KeyError(f"no such blink: {name}")
    stamp = "".join(c if c.isalnum() else "-" for c in str(data.get("aligned_at") or "")) or "undated"
    save_path = os.path.join(folder, f"pending_offset_{stamp}.json")
    with open(save_path, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    report, errors = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(report), contextlib.redirect_stderr(errors):
        status = blk.import_saves(root, [save_path], blk.every_pair(root))
    if status != 0 or os.path.exists(save_path):
        # Not installed: set aside (rejected_offset_*), which no tool counts
        # or installs, and said so on the blink page, which stays open.
        if os.path.exists(save_path):
            os.replace(save_path, os.path.join(folder, f"rejected_offset_{stamp}.json"))
        why = [line.strip().removeprefix("[ERROR] ") for line in
               (errors.getvalue() + report.getvalue()).splitlines() if line.strip()]
        raise ValueError("not installed: " + ("; ".join(why[-2:]) if why else "the import did not take it"))
    lines = []
    for line in (line.strip() for line in report.getvalue().splitlines()):
        if line.startswith("Plan:"):
            lines.append(line.split(": ", 2)[-1])        # "Plan:  <item>: <what the blink showed>"
        elif line.startswith(("Installed", "Confirms", "Already", "[ERROR]")) or "disagree" in line:
            lines.append(line)
    tape = next((r["tape"] for r in rev.plan_rows(root)
                 if name.startswith(f"{r['tape']}_repair_")), "")
    due = [t for t, _ in rev.tapes_due_rebuild(root) if t == tape]
    if due:
        lines.append(f"The alignment of {tape} changed: rebuild it before trusting its verdicts -- "
                     f"{os.path.join(rev.REPO, rev.EXAMPLE)} {tape}")
    return " ".join(lines) or "Saved."


def install_donor_blink(root: str, name: str, data: dict) -> str:
    """A Save Offset from a blink against the donor: kept in its folder
    (donor_offset_*, which no tool installs) and written onto its finding --
    the donor frame the build placed is the right one, or it was so many
    frames off and the donor's moment is elsewhere. The DVD alignment is
    not touched. Returns what to say on the finding's page."""
    if data.get("aligned_by") != "blink_compare.sh":
        raise ValueError("not a blink_compare save")
    folder = os.path.join(blink_dir(root, donor=True), name)
    if not re.fullmatch(r"[\w.&+-]+", name) or not os.path.isfile(os.path.join(folder, "donor.json")):
        raise KeyError(f"no such donor blink: {name}")
    with open(os.path.join(folder, "donor.json"), encoding="utf-8") as fh:
        placed = json.load(fh)
    offset = float(data["offset"])
    stamp = "".join(c if c.isalnum() else "-" for c in str(data.get("aligned_at") or "")) or "undated"
    with open(os.path.join(folder, f"donor_offset_{stamp}.json"), "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    frames = (offset - float(placed["offset"])) * float(placed["fps"])
    day = str(data.get("aligned_at") or "")[:10] or "undated"
    if abs(frames) < 0.5:
        text = f"donor blink {day}: the donor frame is the right one."
    else:
        text = (f"donor blink {day}: the donor frame was {frames:+.0f} frame(s) off; the donor's moment is "
                f"{blk.hms(float(placed['dv_secs']) - offset)}, not {placed['donor_time']} -- use that as "
                f"--donor-time in a splice.")
    key = placed["key"]
    plan = os.path.join(root, PLAN)
    dec = rev.plan_decisions(plan).get(key) or rev.Decision((), "")
    if text not in dec.note:
        updated = rev.Decision(dec.marks, rev.add_to_note(dec.note, text))
        if not rev.set_decision(plan, key, updated):
            raise KeyError(f"{key} is not in {PLAN}; regenerate it and reload")
        rev.set_decision(os.path.join(root, "RECAPTURE_PLAN.md"), key, updated)
        rev.confirm_decision(root, key, updated)
        rev.amend_decision(root, key, updated)
    return text


def blink_page(root: str, name: str, key: str, donor: bool = False) -> bytes:
    """The blink's own page, with a bar that goes back to the finding and a
    Save Offset that posts here instead of downloading."""
    with open(os.path.join(blink_dir(root, donor), name, "index.html"), encoding="utf-8") as fh:
        page = fh.read()
    back = "/#" + urllib_quote(json.dumps({"key": key}))
    bar = (f'<div id="guibar" style="position:fixed;bottom:0;left:0;right:0;z-index:1000;display:flex;gap:18px;'
           f'align-items:center;height:34px;padding:0 14px;background:#12324a;color:#e8f4ff;font:14px system-ui">'
           f'<b>{"Blink against the donor" if donor else "Blink for a finding"}</b><span>{html.escape(key)}</span>'
           f'<span style="opacity:.8">nudge until the two rows match, then Save Offset (at nudge 0 too)</span>'
           f'<a href="{html.escape(back)}" style="margin-left:auto;color:#9fd4ff">back without saving</a></div>'
           f'<style>body{{padding-bottom:50px !important}}</style>'
           f'<script>window.BLINK_POST = "/blink/{html.escape(name)}/save";</script>')
    at = page.find("<body")
    at = page.find(">", at) + 1 if at >= 0 else 0
    return (page[:at] + bar + page[at:]).encode()


def urllib_quote(text: str) -> str:
    from urllib.parse import quote
    return quote(text, safe="")


class Handler(BaseHTTPRequestHandler):
    root = ""
    tape = ""
    lock = threading.Lock()
    pairs: dict = {}                  # tape -> blink_align.Pair, for the tapes with a DVD transfer
    blinks: dict = {}                 # blink folder name -> the plan item it was made for

    def log_message(self, fmt, *args):            # the terminal is for errors, not every still
        pass

    def redirect(self, where: str) -> None:
        try:
            self.send_response(HTTPStatus.SEE_OTHER)
            self.send_header("Location", where)
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def reply(self, status: int, body: bytes, kind: str) -> None:
        try:
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass                              # the browser left; what was asked is done

    def reply_json(self, status: int, data) -> None:
        self.reply(status, json.dumps(data).encode(), "application/json")

    def do_GET(self):
        path = unquote(urlparse(self.path).path)
        if path == "/":
            return self.reply(HTTPStatus.OK, PAGE.encode(), "text/html; charset=utf-8")
        if path == "/api/items":
            with self.lock:
                return self.reply_json(HTTPStatus.OK, items(self.root, self.tape, set(self.pairs)))
        m = re.match(r"^/blink/([^/]+)/(.*)$", path)
        if m:
            name, rest = m.group(1), m.group(2)
            if name not in self.blinks:
                return self.reply(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
            donor = name in self.donor_blinks
            if not rest:
                if not os.path.isfile(os.path.join(blink_dir(self.root, donor), name, "index.html")):
                    # Saved and installed: its frames and page are tidied
                    # away. Reloaded, or come back to, it goes to the finding
                    # it was made for, rather than failing on every request.
                    return self.redirect("/#" + urllib_quote(json.dumps({"key": self.blinks[name]})))
                return self.reply(HTTPStatus.OK, blink_page(self.root, name, self.blinks[name], donor),
                                  "text/html; charset=utf-8")
            base = os.path.realpath(os.path.join(blink_dir(self.root, donor), name))
            full = os.path.realpath(os.path.join(base, rest))
            if not full.startswith(base + os.sep) or not os.path.isfile(full):
                return self.reply(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
            kind = {".jpg": "image/jpeg", ".png": "image/png", ".json": "application/json"}.get(
                os.path.splitext(full)[1].lower(), "application/octet-stream")
            with open(full, "rb") as fh:
                return self.reply(HTTPStatus.OK, fh.read(), kind)
        if path.startswith(("/still/", "/pair/", "/frames/", "/rows/")):
            rel = path.split("/", 2)[2]
            full = os.path.realpath(os.path.join(self.root, rel))
            if not full.startswith(os.path.realpath(self.root) + os.sep) or not full.endswith(".png") \
                    or not os.path.isfile(full):
                return self.reply(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
            cut = {"pair": pair_png, "frames": neighbours_png, "rows": rows_png}.get(path.split("/")[1])
            if cut:
                body = cut(full, os.path.getmtime(full))
                if body is not None:
                    return self.reply(HTTPStatus.OK, body, "image/png")
            with open(full, "rb") as fh:
                return self.reply(HTTPStatus.OK, fh.read(), "image/png")
        return self.reply(HTTPStatus.NOT_FOUND, b"not found", "text/plain")

    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/api/stop":
            # The page's "finished" button: the server stops once this reply is
            # sent, serve_forever returns, and the command that started it ends.
            self.reply_json(HTTPStatus.OK, {"stopped": True})
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            return
        if path == "/api/blink":
            try:
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                key = str(body["key"])
                donor = body.get("with") == "donor"
                name = make_blink(self.root, key, self.pairs, donor)
            except (KeyError, ValueError, TypeError, OSError) as exc:
                return self.reply_json(HTTPStatus.BAD_REQUEST, {"error": str(exc).strip("'\"")})
            self.blinks[name] = key
            if donor:
                self.donor_blinks.add(name)
            return self.reply_json(HTTPStatus.OK, {"url": f"/blink/{name}/"})
        m = re.match(r"^/blink/([^/]+)/save$", path)
        if m:
            name = m.group(1)
            try:
                if name not in self.blinks:
                    raise KeyError(f"no such blink: {name}")
                data = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                with self.lock:
                    if name in self.donor_blinks:
                        said = install_donor_blink(self.root, name, data)
                    else:
                        said = install_blink(self.root, name, data)
                        self.pairs.update(blink_pairs(self.root))     # the working alignment changed
            except (KeyError, ValueError, TypeError, OSError) as exc:
                return self.reply_json(HTTPStatus.BAD_REQUEST, {"error": str(exc).strip("'\"")})
            print(f"Blink {name}: {said}", flush=True)
            back = json.dumps({"key": self.blinks[name], "said": said})
            return self.reply_json(HTTPStatus.OK, {"next": "/#" + urllib_quote(back)})
        if path != "/api/decide":
            return self.reply(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            key, marks, note = body["key"], list(body.get("marks") or []), str(body.get("note") or "")
            with self.lock:
                save(self.root, key, marks, note)
        except (KeyError, ValueError, TypeError) as exc:
            return self.reply_json(HTTPStatus.BAD_REQUEST, {"error": str(exc).strip("'\"")})
        return self.reply_json(HTTPStatus.OK, {"saved": key})


def blink_pairs(root: str) -> dict:
    """tape -> blink_align.Pair for every tape of the tree with a DVD
    transfer and an alignment: the tapes whose findings can be blinked."""
    with contextlib.redirect_stdout(io.StringIO()):
        return {p.tape: p for p in blk.every_pair(root)}


def serve(root: str, port: int = 0, tape: str = "", pairs: dict | None = None) -> ThreadingHTTPServer:
    root = os.path.abspath(root)
    handler = type("RootHandler", (Handler,), {"root": root, "lock": threading.Lock(), "tape": tape,
                                               "pairs": dict(blink_pairs(root) if pairs is None else pairs),
                                               "blinks": {}, "donor_blinks": set()})
    return ThreadingHTTPServer(("127.0.0.1", port), handler)


def open_in_browser(url: str) -> bool:
    if not shutil.which("xdg-open"):
        return False
    try:
        subprocess.Popen(["xdg-open", url], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return False
    return True


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Dropout decisions</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
:root { --bg:#111418; --panel:#1b2027; --line:#2c333d; --fg:#e6e9ee; --muted:#9aa3ad; --accent:#5cc8ff;
  --ok:#62d38a; --warn:#ffb454; --bad:#ff6b6b; }
@media (prefers-color-scheme: light) { :root:not([data-theme="dark"]) { --bg:#f4f5f7; --panel:#ffffff;
  --line:#d9dde3; --fg:#1b1f24; --muted:#5d6670; --accent:#0a6ebd; --ok:#1c8a4a; --warn:#a86400; --bad:#c62828; } }
* { box-sizing:border-box; }
/* The controls grow with the window: 14px text on a 1920-wide one, about
   21px on a 4K one at 100%, where 14px is too small to read across a desk.
   The picture is limited by the window's width, so they take height the
   picture leaves unused. */
html { font-size:clamp(14px, 0.55vw, 24px); }
html, body { margin:0; height:100%; background:var(--bg); color:var(--fg); font-family:system-ui, sans-serif;
  line-height:1.4; }
body { font-size:1rem; }
/* The panel is the same height on every finding, so neither the picture
   above it nor the boxes and buttons in it move from one finding to the
   next; a longer text scrolls within its own column. */
#app { display:grid; grid-template-rows:1fr 14.5em; height:100vh; }
/* The picture takes every pixel the controls do not: a side-by-side pair is
   wider than the screen is tall, so the controls sit in one strip below it. */
#view { position:relative; overflow:auto; background:#000; min-height:0; }
#view img { display:block; margin:0 auto; cursor:zoom-in; }
#view.zoomed img { cursor:zoom-out; }
#panel { display:grid; grid-template-columns:minmax(16em,1fr) minmax(18em,1.4fr) minmax(17em,1fr) minmax(18em,1.2fr);
  gap:1em; padding:0.6em 1em 0.7em; background:var(--panel); border-top:1px solid var(--line); min-height:0; }
#panel > div { min-width:0; overflow:auto; }
#panel select, #panel button { background:var(--bg); color:var(--fg); border:1px solid var(--line);
  border-radius:0.3em; padding:0.3em 0.6em; font:inherit; cursor:pointer; }
#panel button:hover { border-color:var(--accent); }
#panel button:disabled { opacity:0.35; cursor:default; border-color:var(--line); }
#panel select { max-width:100%; }
#tape { flex:1 1 8em; min-width:0; }
/* A label stays on the line of its buttons, which wrap beside it. */
.row.keep { flex-wrap:nowrap; align-items:flex-start; }
.row.keep > .what { padding-top:0.35em; }
.row.keep > .row { flex:1 1 auto; min-width:0; }
.row { display:flex; gap:0.45em; align-items:center; flex-wrap:wrap; margin-bottom:0.45em; }
#pos { color:var(--muted); font-variant-numeric:tabular-nums; min-width:5em; text-align:center; cursor:pointer; }
#goto { width:5em; background:var(--bg); color:var(--fg); border:1px solid var(--accent); border-radius:0.3em;
  font:inherit; padding:0.2em 0.4em; }
#title { font-size:1.08em; font-weight:600; margin:0 0 0.15em; }
.label { font-weight:600; margin:2px 0 4px; }
.label.splice { color:#2ec4b6; } .label.recapture { color:var(--bad); } .label.repair { color:var(--warn); }
.label.inspect { color:#e6d200; } .label.missed { color:#c77dff; } .label.minor { color:var(--ok); }
.label.accept { color:#5c9dff; }
.details { color:var(--muted); font-size:0.9em; margin:0; padding-left:1.15em; }
.what { color:var(--muted); min-width:4.6em; }
/* The view and zoom shown are filled in: which is on is seen at a glance. */
#panel button.on { background:var(--accent); border-color:var(--accent); color:#000; font-weight:600; }
#boxes { display:flex; flex-wrap:wrap; gap:0.15em 0.9em; }
.box { display:flex; align-items:center; gap:0.45em; padding:0.2em 0.15em; cursor:pointer; }
.box input { width:1.3em; height:1.3em; cursor:pointer; }
.box kbd { color:var(--muted); font-size:0.78em; border:1px solid var(--line); border-radius:0.2em; padding:0 0.3em; }
.box.proposed span::after { content:" (proposed)"; color:var(--muted); font-size:0.85em; }
.box.align { border-left:1px dashed var(--line); padding-left:0.7em; }
.box.off { opacity:0.35; cursor:default; }
.box.off input { cursor:default; }
#blink[hidden] { display:inline-block; visibility:hidden; }
.row.nav { margin-top:0.6em; }
.row.nav button { padding:0.4em 1em; }
.row.nav + .row.nav { margin-top:0; }
.actions { position:sticky; bottom:0; background:var(--panel); padding-bottom:0.2em; }
#said { font-size:0.9em; margin:0.45em 0 0; padding:0.3em 0.6em; border-left:3px solid var(--accent); }
#said:empty { display:none; }
textarea { width:100%; height:calc(100% - 1.6em); min-height:5em; resize:none; background:var(--bg); color:var(--fg);
  border:1px solid var(--line); border-radius:0.3em; padding:0.45em; font:inherit; }
#status { margin-top:0.3em; font-size:0.85em; color:var(--muted); min-height:1.4em; }
#status.err { color:var(--bad); }
.help { color:var(--muted); font-size:0.82em; margin-top:0.45em; }
@media (max-width:1100px) { #app { grid-template-rows:1fr 48vh; } #panel { grid-template-columns:1fr 1fr; } }
</style></head><body>
<div id="app">
  <div id="view"><img id="img" alt=""></div>
  <div id="panel">
    <div>
      <div class="row keep">
        <select id="tape" title="tape"></select>
        <select id="filter" title="which findings">
          <option value="all">every finding</option>
          <option value="act">to act on: splice, recapture, repair</option>
          <option value="open">not yet decided</option>
          <option value="doubt">marked undecided</option>
          <option value="done">decided</option>
          <option value="misaligned">marked misaligned</option>
          <option value="changed">proposal changed since decided</option>
        </select>
      </div>
      <!-- The same buttons on every finding, those it has no picture for
           greyed out: a button is always in the same place. -->
      <div class="row keep"><span class="what">view:</span><span id="views" class="row" style="margin:0">
        <button data-view="side by side">side by side</button><button data-view="frames around">frames around</button>
        <button data-view="rows">rows</button></span></div>
      <div class="row keep"><span class="what">DV with:</span><span id="others" class="row" style="margin:0">
        <button data-other="DVD" title="the DVD transfer of the same moment">DVD</button>
        <button data-other="donor" title="another capture of the same tape">donor</button></span></div>
      <div class="row keep"><span class="what">zoom:</span><span id="zoom" class="row" style="margin:0">
        <button data-z="1" title="the whole picture, as large as the window allows">fit</button>
        <button data-z="2" title="twice the fitted size; click the picture where to look">2&times;</button>
        <button data-z="4" title="four times the fitted size; click the picture where to look">4&times;</button></span></div>
    </div>
    <div>
      <div id="title"></div>
      <div id="label" class="label"></div>
      <ul id="details" class="details"></ul>
      <div id="said"></div>
    </div>
    <div>
      <div id="boxes"></div>
      <!-- Moving on sits right under the boxes: decide, then next, without
           crossing the screen. The two rows stay at the foot of the column
           when it is too short for them, so moving on and blinking are
           always in sight. -->
      <div class="actions">
      <div class="row nav">
        <button id="first" title="the first finding of the list (Home)">&#8676; first</button>
        <button id="prev" title="previous finding">&larr; previous</button>
        <span id="pos" title="click (or g) and type a number to go to that finding"></span>
        <input id="goto" type="number" min="1" hidden title="the finding to go to: Enter goes, Esc does not">
        <button id="next" title="next finding">next &rarr;</button>
        <button id="last" title="the last finding of the list (End)">last &#8677;</button>
      </div>
      <div class="row nav">
        <button id="undecided" title="the next finding not yet decided, from the start if none follows (u)">next undecided &#8677;</button>
        <button id="blink" title="blink comparison at this moment, to see whether the DV and DVD rows are the same moment" hidden>blink this moment</button>
        <button id="keep" title="keep this decision as it stands, now that the finding proposes something else (c)" hidden>keep decision</button>
        <button id="stop" title="save what is typed, then stop this page: the command in the terminal ends">finished: stop the page</button>
      </div>
      </div>
      <div id="status"></div>
    </div>
    <div>
      <label for="note">note</label>
      <textarea id="note" placeholder="what the stills showed, what you want done"></textarea>
      <div class="help">Click the box for what the moment needs and say why in the note; every change is written
        to REVIEW_PLAN.md as you make it. When you are done, click "finished: stop the page". Shortcuts: &larr; &rarr; (j k) move, Home first, End last, g go to a number, u next undecided, 1&ndash;9 boxes, n note, c keep a decision, Esc leave it,
        s next picture, z zoom, b blink. Click the picture to zoom in there, click again to fit.</div>
    </div>
  </div>
</div>
<script>
let all = [], shown = [], at = 0, noteTimer = null, said = {};
const BOX_ORDER = __BOX_ORDER__;              // build_dropout_findings.BOX_ORDER
// The view and what the DV is shown with are the reviewer's choices, kept
// from finding to finding: a finding without that picture shows the nearest
// one it has, and the choice stands for the next.
let view = "side by side", other = "DVD";
try { const v = JSON.parse(localStorage.getItem("dropout-review-view") || "{}");
      if (v.view) view = v.view; if (v.other) other = v.other; } catch (e) {}
function viewOf(i, s) {
  const donor = s.label.startsWith("donor ");
  const kind = donor ? s.label.slice(6) : s.label;
  // A mark's own still -- the frames you marked, over the DVD -- is its side
  // by side.
  return {kind: kind === "missed" ? "side by side" : kind, other: donor ? "donor" : i.compared ? "DVD" : ""};
}
function pick(i) {
  const vs = i.stills.map(s => viewOf(i, s));
  const n = [v => v.kind === view && v.other === other, v => v.kind === view, v => v.other === other, () => true]
    .map(f => vs.findIndex(f)).find(n => n >= 0);
  return n === undefined ? -1 : n;
}
function choose(v, o) {
  if (v) view = v; if (o) other = o;
  try { localStorage.setItem("dropout-review-view", JSON.stringify({view, other})); } catch (e) {}
  show();
}
const $ = id => document.getElementById(id);
function status(text, err) { $("status").textContent = text; $("status").className = err ? "err" : ""; }
async function load() {
  const r = await fetch("/api/items"); all = await r.json();
  // What the plan holds for each finding: the state a refused save goes back to.
  for (const i of all) i.saved = {marks: i.marks.slice(), note: i.note};
  const tapes = [...new Set(all.map(i => i.short))];
  $("tape").innerHTML = '<option value="">every tape</option>' + tapes.map(t => `<option>${t}</option>`).join("");
  // Back from a blink: the finding it was made for, and what the blink did.
  let back = null;
  try { back = location.hash.length > 1 ? JSON.parse(decodeURIComponent(location.hash.slice(1))) : null; }
  catch (e) { back = null; }
  if (back && back.key) {
    if (back.said) said[back.key] = back.said;
    history.replaceState(null, "", "/");
  }
  try { const s = JSON.parse(localStorage.getItem("dropout-review") || "{}");
        if (s.tape !== undefined) $("tape").value = s.tape; if (s.filter) $("filter").value = s.filter;
        if (back && back.key && !shownWith(back.key)) { $("tape").value = ""; $("filter").value = "all"; }
        refilter(back && back.key ? back.key : s.key); } catch (e) { refilter(back && back.key); }
}
function shownWith(key) {
  const i = all.find(x => x.key === key);
  return Boolean(i) && matches(i, $("tape").value, $("filter").value);
}
// Decided means a decision ticked -- splice, recapture, repair or ignore --
// as the closing summary counts it; a note or misaligned alone is not one.
const decided = i => i.marks.some(m => ["splice", "recapture", "repair", "ignore"].includes(m));
// To act on: decided splice, recapture or repair -- or, while nothing is
// decided on it, proposing one. A finding decided ignore is not.
const toActOn = i => i.marks.some(m => ["splice", "recapture", "repair"].includes(m)) ||
  (!decided(i) && !["minor", "accept", "dismiss"].includes(i.action));
// Whether a finding is among those the tape and filter choices show: the one
// rule for the list and for the finding a blink comes back to.
function matches(i, tape, f) {
  return (!tape || i.short === tape) && (
    f === "all" || (f === "act" && toActOn(i)) ||
    (f === "open" && !decided(i)) || (f === "done" && decided(i)) ||
    (f === "misaligned" && i.marks.includes("misaligned")) ||
    (f === "changed" && i.changed) ||
    (f === "doubt" && i.marks.includes("undecided")));
}
function keep() { try { localStorage.setItem("dropout-review", JSON.stringify(
  {tape: $("tape").value, filter: $("filter").value, key: shown[at] && shown[at].key})); } catch (e) {} }
// The list is made when the tape or filter is chosen, and when the page
// loads; working through it changes neither its order nor its length, so
// the position counts up to a fixed total and "previous" goes back to a
// finding just decided. A finding `key` the list no longer holds -- decided
// since, under "not yet decided" -- is followed by the next it does hold.
function refilter(key) {
  const tape = $("tape").value, f = $("filter").value;
  shown = all.filter(i => matches(i, tape, f));
  const place = new Map(all.map((i, n) => [i, n]));
  const from = key ? all.findIndex(i => i.key === key) : -1;
  at = Math.max(0, shown.findIndex(i => place.get(i) >= from)); show();
}
function show() {
  const i = shown[at];
  $("pos").textContent = shown.length ? `${at + 1} / ${shown.length}` : "nothing to show";
  if (!i) { $("img").removeAttribute("src"); $("title").textContent = ""; $("boxes").innerHTML = ""; return; }
  $("title").textContent = `${i.short}  ${i.time}`;
  $("label").textContent = i.label; $("label").className = "label " + i.action;
  $("details").innerHTML = [i.what, ...i.details].map(d => `<li>${esc(d)}</li>`).join("");
  $("keep").hidden = !i.changed;
  const vs = i.stills.map(s => viewOf(i, s)), n = pick(i), cur = vs[n] || {};
  for (const b of $("views").children || []) {
    b.disabled = !vs.some(v => v.kind === b.dataset.view); b.classList.toggle("on", cur.kind === b.dataset.view);
  }
  for (const b of $("others").children || []) {
    b.disabled = !vs.some(v => v.other === b.dataset.other && v.kind === cur.kind);
    b.classList.toggle("on", cur.other === b.dataset.other);
  }
  $("img").src = n >= 0 ? i.stills[n].url : "";
  // Every box in its one place: one the finding does not offer (splice with
  // no other capture) is there, greyed out, so none moves between findings.
  // What the finding proposes is marked, not moved.
  $("boxes").innerHTML = BOX_ORDER.map((b, n) => {
    const offered = i.boxes.includes(b);
    return `<label class="box${b === i.proposed ? " proposed" : ""}${b === "misaligned" ? " align" : ""}${offered ? "" : " off"}">
    <input type="checkbox" data-box="${b}" ${shownMarks(i).includes(b) ? "checked" : ""} ${offered ? "" : "disabled"}><span>${b}</span><kbd>${n + 1}</kbd></label>`;
  }).join("");
  $("note").value = i.note;
  status(decided(i) ? "decided" : "not yet decided: ignore unless you tick otherwise");
  $("blink").hidden = !canBlink(i);
  $("blink").textContent = blinkWith(i) === "donor" ? "blink against the donor" : "blink this moment";
  $("said").textContent = said[i.key] ? "Blink: " + said[i.key] : "";
  keep();
  // The stills are several megabytes each: fetch the next event's while this one is looked at.
  const nx = shown[at + 1]; if (nx && pick(nx) >= 0) new Image().src = nx.stills[pick(nx)].url;
}
function esc(s) { return String(s).replace(/[&<>]/g, c => ({"&": "&amp;", "<": "&lt;", ">": "&gt;"}[c])); }
// Saves go one at a time, in the order they were made, each carrying the
// item's boxes and note as they were when it was made: a slower earlier
// request cannot land after a later one. A save refused, or that cannot
// reach the server, is kept until a later save of the same finding succeeds;
// "finished: stop the page" sends those again first, and stops the page only
// once every one is saved.
let chain = Promise.resolve(), made = 0;
const latest = new Map(), failed = new Map();
function enqueue(what, op) {
  const seq = ++made; latest.set(what, seq);
  chain = chain.then(async () => {
    let ok = false;
    try { ok = await op(seq); } catch (e) { status("not saved: " + e, true); }
    if (ok && (failed.get(what)?.seq ?? 0) < seq) failed.delete(what);
    else if (!ok && latest.get(what) === seq) failed.set(what, {op, seq});
  });
  return chain;
}
function save() {
  const i = shown[at]; if (!i) return chain;
  i.marks = [...document.querySelectorAll("#boxes input:checked")].map(x => x.dataset.box);
  i.note = $("note").value;
  const sent = {marks: i.marks.slice(), note: i.note};
  const body = JSON.stringify({key: i.key, marks: i.marks.slice(), note: i.note.replace(/\s+/g, " ").trim()});
  const what = "decide " + i.key;
  // Each finding keeps what the server last confirmed (i.saved). A save
  // refused, with no later save of the finding waiting behind it, puts its
  // boxes back to that, so nothing takes an unsaved decision for made:
  // moving on would otherwise drop it from "not yet decided". The note as
  // typed stays in its box, and the save is kept to be sent again.
  return enqueue(what, async seq => {
    let ok = false, out = {};
    try {
      const r = await fetch("/api/decide", {method: "POST", headers: {"Content-Type": "application/json"}, body});
      out = await r.json(); ok = r.ok;
    } catch (e) { out = {error: "not saved: " + e}; }
    const last = latest.get(what) === seq;
    if (!ok) {
      if (last && i.saved) { i.marks = i.saved.marks.slice(); if (shown[at] === i) show(); }
      status((out.error || "not saved") + " -- finished: stop the page sends it again", true);
      return false;
    }
    i.saved = sent;
    if (last) i.marks = sent.marks.slice();
    status("saved to REVIEW_PLAN.md");
    if (i.changed) {                 // decided again on what it proposes now
      i.changed = false;
      i.details = i.details.filter(d => !d.startsWith("decided when it proposed"));
      if (shown[at] === i) {
        // The panel says so at once. The boxes and note are left as they
        // are -- they may be in the middle of an edit.
        $("details").innerHTML = [i.what, ...i.details].map(d => `<li>${esc(d)}</li>`).join("");
        $("keep").hidden = true;
        if (!matches(i, $("tape").value, $("filter").value))
          status("decided again on what it proposes now; it leaves this list when the list is chosen again");
      }
    }
    return true;
  });
}
// A note still being typed is saved before the page shows anything else.
async function flush() {
  if (noteTimer) { clearTimeout(noteTimer); noteTimer = null; save(); }
  await chain;
}
// A finding with no decision shows ignore ticked; moving on from it with
// only that saves it as ignore, so passing over a finding is deciding it,
// while one never shown stays undecided. Undecided, ticked, keeps it
// undecided on purpose: it comes back in the next pass.
const ACTIONS = ["splice", "recapture", "repair", "ignore"];
const CHOICES = ACTIONS.concat(["undecided"]);
function shownMarks(i) {
  return i.marks.some(m => CHOICES.includes(m)) ? i.marks : i.marks.concat(["ignore"]);
}
function settleIgnore() {
  const i = shown[at];
  if (!i || i.marks.some(m => CHOICES.includes(m))) return chain;
  return save();                                     // the boxes on screen: ignore, and any misaligned
}
async function go(d) {
  await flush();
  await settleIgnore();
  if (!shown.length) { show(); return; }
  at = Math.min(shown.length - 1, Math.max(0, at + d)); show();
}
$("prev").onclick = () => go(-1); $("next").onclick = () => go(1);
// Back to the start of the list -- after a rebuild the page comes back to
// where it was left, which is the end of the last review.
// A jump leaves the finding as it was: only stepping past one decides it.
async function goTo(k) {
  await flush();
  if (!shown.length) { show(); return; }
  at = Math.min(shown.length - 1, Math.max(0, k)); show();
}
// Going to a finding by its place in the list: the position becomes a field,
// a number and Enter go there -- a jump, deciding nothing on the way, as
// Home and End do -- and Esc or leaving the field goes nowhere.
function askPosition() {
  if (!shown.length) return;
  const f = $("goto");
  f.max = String(shown.length); f.value = String(at + 1);
  $("pos").hidden = true; f.hidden = false; f.focus(); if (f.select) f.select();
}
function closePosition() { $("goto").hidden = true; $("pos").hidden = false; }
$("pos").onclick = askPosition;
$("goto").onkeydown = e => {
  if (e.key === "Enter") {
    e.preventDefault();
    const n = parseInt($("goto").value, 10);
    closePosition();
    if (n >= 1) goTo(Math.min(n, shown.length) - 1);
  } else if (e.key === "Escape") { e.preventDefault(); closePosition(); }
};
$("goto").onblur = closePosition;
// Keep the decision as it stands on a finding whose proposal changed since:
// its boxes and note go in again, on what it proposes now.
$("keep").onclick = () => save();
// The next finding nothing is decided on yet, wrapping round to the start.
function nextUndecided() {
  for (let n = 1; n <= shown.length; n++) {
    const k = (at + n) % shown.length;
    if (!decided(shown[k])) return k;
  }
  return at;
}
$("first").onclick = () => goTo(0); $("last").onclick = () => goTo(shown.length - 1);
// Finished: what is typed is saved, then the page's server is stopped -- the
// command that started it in the terminal ends, as Ctrl-C there would. A
// finding passed over is not decided by stopping.
$("stop").onclick = async () => {
  // What could not be saved before this click is sent again, once each,
  // unless a later change to the same thing has been saved since. What
  // fails now is sent again by the next click.
  const before = [...failed];
  await flush();
  for (const [what, f] of before) if (failed.get(what) === f) enqueue(what, f.op);
  await chain;
  if (failed.size) {
    status(`not stopped: ${failed.size} decision(s) could not be saved (${[...failed.keys()].join("; ")}) -- ` +
           "the page stays open; click finished again to try once more, or note them first", true);
    return;
  }
  try {
    const r = await fetch("/api/stop", {method: "POST", headers: {"Content-Type": "application/json"}, body: "{}"});
    if (!r.ok) throw new Error("refused");
    status("stopped: close this tab; the command in the terminal has ended");
  } catch (e) { status("the page could not be stopped from here: press Ctrl-C in the terminal", true); }
};
$("undecided").onclick = () => goTo(nextUndecided());
// A blink is made at the finding's moment (10-15 s) and opens in this tab;
// its Save Offset brings the page back here with what it showed.
// The blink is against what the DV is shown with: the DVD, or the donor
// capture where that is chosen -- to see that the donor's frame is the
// DV's, which a DVD blink cannot tell.
function blinkWith(i) {
  const n = pick(i);
  return n >= 0 && viewOf(i, i.stills[n]).other === "donor" ? "donor" : "dvd";
}
function canBlink(i) { return blinkWith(i) === "donor" ? i.donor_blink : i.blinkable; }
async function blink() {
  const i = shown[at]; if (!i || !canBlink(i) || $("blink").disabled) return;
  $("blink").disabled = true;                 // at once: a second click must not start a second blink
  await flush();
  status("making the blink (10-15 s)...");
  try {
    const r = await fetch("/api/blink", {method: "POST", headers: {"Content-Type": "application/json"},
                                         body: JSON.stringify({key: i.key, with: blinkWith(i)})});
    const out = await r.json();
    if (r.ok) { location.href = out.url; return; }
    status(out.error || "no blink", true);
  } catch (e) { status("no blink: " + e, true); }
  $("blink").disabled = false;
}
$("blink").onclick = blink;
$("tape").onchange = async () => { await flush(); refilter(); };
$("filter").onchange = async () => { await flush(); refilter(); };
// The zoom is the reviewer's choice, kept across findings, reloads and the
// trip to a blink and back. Fit is the whole picture as large as the view
// allows -- a still far taller than wide (the magnified rows) fits the width
// and scrolls down instead of shrinking to a sliver; 2x and 4x are that size
// doubled and doubled again, the view scrolled to the place looked at.
let zoom = 1;
function place(cx, cy) {
  const v = $("view"), im = $("img"), nw = im.naturalWidth, nh = im.naturalHeight;
  if (!nw || !nh || !v.clientWidth) return;
  // The point looked at, as a fraction of the picture, before resizing: the
  // view's centre, less the margin a picture narrower or shorter than the
  // view is centred by (the picture's offset in the view).
  const frac = (at, size) => Math.min(1, Math.max(0, at / (size || 1)));
  const fx = cx === undefined ? frac(v.scrollLeft + v.clientWidth / 2 - im.offsetLeft, im.offsetWidth) : cx;
  const fy = cy === undefined ? frac(v.scrollTop + v.clientHeight / 2 - im.offsetTop, im.offsetHeight) : cy;
  let s = Math.min(v.clientWidth / nw, v.clientHeight / nh);
  if (nh * v.clientWidth / nw > 2 * v.clientHeight) s = v.clientWidth / nw;
  const w = Math.floor(nw * s * zoom), h = Math.floor(nh * s * zoom);
  im.style.width = w + "px"; im.style.height = h + "px";
  im.style.marginTop = h < v.clientHeight ? Math.floor((v.clientHeight - h) / 2) + "px" : "0";
  v.classList.toggle("zoomed", zoom > 1);
  // The same point at the view's centre, the picture's new offset read
  // after its resizing.
  v.scrollLeft = im.offsetLeft + fx * w - v.clientWidth / 2;
  v.scrollTop = im.offsetTop + fy * h - v.clientHeight / 2;
}
function setZoom(z, cx, cy) {
  zoom = z;
  document.querySelectorAll("#zoom button").forEach(b => b.classList.toggle("on", +b.dataset.z === z));
  try { localStorage.setItem("dropout-review-zoom", String(z)); } catch (e) {}
  place(cx, cy);
}
try { const z = +localStorage.getItem("dropout-review-zoom"); setZoom([1, 2, 4].includes(z) ? z : 1); }
catch (e) { setZoom(1); }
$("zoom").onclick = e => { if (e.target.dataset.z) setZoom(+e.target.dataset.z); };
// A new picture keeps the zoom and the place looked at.
$("img").onload = () => place();
window.addEventListener("resize", () => place());
// Clicking the picture zooms in where it was clicked; clicking a zoomed
// picture fits it again.
$("img").onclick = e => {
  const r = $("img").getBoundingClientRect();
  if (zoom > 1) setZoom(1, 0.5, 0.5);
  else setZoom(2, (e.clientX - r.left) / r.width, (e.clientY - r.top) / r.height);
};
$("views").onclick = async e => { if (e.target.dataset.view) { await flush(); choose(e.target.dataset.view); } };
$("others").onclick = async e => { if (e.target.dataset.other) { await flush(); choose(null, e.target.dataset.other); } };
// Ignore, undecided and the actions exclude each other: ticking one clears
// the other kinds. Splice, recapture and repair may be ticked together
// (recapture, and repair where the recapture fails).
const kindOf = b => b === "ignore" || b === "undecided" ? b : "action";
$("boxes").onchange = e => {
  const t = e && e.target;
  const b = t && t.dataset ? t.dataset.box : "";
  if (t && t.checked && CHOICES.includes(b)) {
    for (const x of document.querySelectorAll("#boxes input")) {
      const o = x.dataset.box;
      if (o !== b && CHOICES.includes(o) && kindOf(o) !== kindOf(b)) x.checked = false;
    }
  }
  save();
};
$("note").oninput = () => {
  if (shown[at]) shown[at].note = $("note").value;          // kept on the item as it is typed
  clearTimeout(noteTimer); noteTimer = setTimeout(() => { noteTimer = null; save(); }, 600);
};
window.addEventListener("beforeunload", () => { if (noteTimer) { clearTimeout(noteTimer); save(); } });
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
  if (e.target === $("note")) { if (e.key === "Escape") $("note").blur(); return; }
  if (e.target.tagName === "SELECT" && !takeFromList(e)) return;
  if (e.target === $("goto")) return;              // its own keys (gotoKeys)
  const i = shown[at];
  if (e.key === "Home") goTo(0);
  else if (e.key === "g") { e.preventDefault(); askPosition(); }
  else if (e.key === "End") goTo(shown.length - 1);   // the last finding; a jump decides nothing
  else if (e.key === "u") goTo(nextUndecided());
  else if (e.key === "c" && shown[at] && shown[at].changed) save();
  else if (e.key === "ArrowRight" || e.key === "k") go(1);
  else if (e.key === "ArrowLeft" || e.key === "j") go(-1);
  else if (e.key === "n") { e.preventDefault(); $("note").focus(); }
  else if (e.key === "z") setZoom(zoom === 4 ? 1 : zoom * 2);
  else if (e.key === "b") blink();
  else if (e.key === "s" && i && i.stills.length) {
    const kinds = [...new Set(i.stills.map(s => viewOf(i, s).kind))];
    flush().then(() => choose(kinds[(kinds.indexOf(viewOf(i, i.stills[pick(i)]).kind) + 1) % kinds.length]));
  }
  else if (/^[1-9]$/.test(e.key) && i) {
    const box = document.querySelectorAll("#boxes input")[+e.key - 1];
    if (box && !box.disabled) { box.checked = !box.checked; $("boxes").onchange({target: box}); }
  }
});
load();
</script></body></html>
""".replace("__BOX_ORDER__", json.dumps(list(rev.BOX_ORDER)))


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Decide the dropout findings in the browser and record the decisions in REVIEW_PLAN.md.",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    parser.add_argument("--root", default=rev.DEFAULT_ROOT, metavar="DIR",
                        help=f"the findings tree (default: {rev.DEFAULT_ROOT})")
    parser.add_argument("--tape", default="", metavar="TAPE", help="only this tape's events (its folder name)")
    parser.add_argument("--port", type=int, default=None, metavar="N",
                        help=f"port on this machine (default: {DEFAULT_PORT}, the same every time, so the page "
                             f"comes back to where you left off; 0 for any free one)")
    parser.add_argument("--no-open", action="store_true", help="print the address; do not open a browser")
    parser.add_argument("--no-plan", action="store_true",
                        help="use REVIEW_PLAN.md as it is rather than regenerating it first")
    parser.add_argument("-V", "--version", action="version", version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        parser.error(f"not a directory: {root}")
    if not args.no_plan:
        print(f"Plan:   {rev.write_plan(root)} (regenerated; every mark and note kept)")
    if args.tape and not any(args.tape in (r["tape"], rev.short_tape(r["tape"])) for r in rev.plan_rows(root)):
        parser.error(f"no tape {args.tape!r} in {root}")
    try:
        server = serve(root, DEFAULT_PORT if args.port is None else args.port, args.tape)
    except OSError as exc:
        if args.port is not None:
            parser.error(f"port {args.port}: {exc.strerror or exc}")
        # Taken -- most often by this page still running in another terminal.
        print(f"[WARN] port {DEFAULT_PORT} is in use (is decide_dropouts_gui.py already running?); on another "
              f"port the page starts at the first finding and your view and zoom choices are not remembered",
              file=sys.stderr)
        server = serve(root, 0, args.tape)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    blinkable = len(server.RequestHandlerClass.pairs)
    print(f"Review: {url}   (the page's \"finished: stop the page\" button stops it, or Ctrl-C here)")
    print(f"Blink:  the findings of {blinkable} tape(s) with a DVD transfer can be blinked from the page (b)")
    if not args.no_open:
        open_in_browser(url)
    try:
        server.serve_forever()
        print("Stopped from the page.")
    except KeyboardInterrupt:
        print()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
