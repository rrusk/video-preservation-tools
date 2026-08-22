#!/usr/bin/env python3
"""
review_repairs.py - Each place apply_repairs.py repaired a capture, looked
    at in turn: the stills of its frames (as captured left, repaired right,
    the repaired rows marked red) fit to a window as wide as the screen,
    then the place in motion -- as captured beside repaired, at a fifth of
    full speed, looping -- before the next place.

The repaired frames are read from the repaired DV, the frames as captured
from the record's original/ folder, so the capture itself need not be at
hand (it is not once a repair has replaced it, as when the capture was
already a _repaired.dv). Frames repaired within GAP_SECONDS of each other
are one place, shown in motion from --lead seconds before its first to
--lead after its last. Every repaired frame is checked against the record
first: a DV this record did not make is refused, not compared.

With no RECORD, the tape in the work folder whose repairs are written and
not yet copied back is reviewed (--tape picks one where there are several).
After copying back, name the artifacts folder beside the capture; the
repaired DV is found beside it.

The windows say what matters; the terminal has a line a place. In a band
below the picture, never over it, each window says the place and what in
it to look at hardest -- frames two findings repair (their mean where both
fill the same rows), as apply_repairs.py asks, and frames whose every
video segment was replaced (the whole picture DV-encoded once more) -- the
frame shown and its time; on a repaired frame how it was repaired and its
rows, with COMBINED REPAIR (orange) or WHOLE PICTURE RE-ENCODED (yellow)
where so; and the keys, for the first seconds and again on h. In motion
the band names the two pictures and a bar along its foot is the clip, each
repaired frame a tick on it (orange where combined) and the frame shown a
white one; on a repaired frame its rows are marked in the gap between the
two pictures. The places to look at hardest are named in the terminal
first.

Zoom and pan are kept from still to still and from place to place, the
stills' apart from the motion's.

Keys, stills: Right or Space next still (from the last, on to the motion),
Left previous, + and - zoom, Alt+arrows pan, 0 fit, h keys, q on to the
motion, Q stop.
Keys, motion: Space pause, . and , a frame on or back, r the next repaired
frame (paused there), [ and ] slower and faster, s full speed or back, d
each field in turn (bottom first), + and - zoom, Alt+arrows pan, 0 fit,
h keys, q next place, Q stop. Closing a window, or
mpv ending any other way, stops the review as not finished; --start takes
it up at the place it stopped.

Usage:
    review_repairs.py [RECORD] [--dv FILE] [--work DIR] [--tape TAPE]
                      [--speed RATE] [--lead SECONDS] [--start N]
                      [--stills-only | --motion-only]
"""
from __future__ import annotations

import argparse
import contextlib
import glob
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile

__version__ = "1.0.0"

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("VIDEO_PRESERVATION_ROOT") or os.path.expanduser("~/VideoPreservation")
DEFAULT_WORK = os.path.join(ROOT, "dv_repairs")
STATE = "state.json"
RECORD = "repair_record.json"
WRITTEN = ("written", "verified")  # stages whose copy holds the repairs and is still in the work folder
GAP_SECONDS = 2.0                  # repaired frames closer than this are one place
SPLIT = 16                         # columns between as captured and repaired, a multiple of 4 (yuv411p): black,
                                   # but the rows a frame's repair changed, red (orange where combined)
NEXT, STOP = 11, 10                # mpv's exit status for q (go on) and Q (stop): its own are 0 to 4
BAND = {"stills": 0.2, "motion": 0.25}  # of the window's height, below the picture, for the text alone

STILLS_KEYS = """\
RIGHT script-message rr-next
SPACE script-message rr-next
LEFT playlist-prev
BS playlist-prev
"""
# d shows each field in turn, bottom first as NTSC DV is, whatever field
# order mpv would take from the clip.
MOTION_KEYS = """\
s cycle-values speed 1.0 {speed}
d vf toggle @fields:yadif=mode=send_field:parity=bff
r script-message rr-jump
"""
VIEW_KEYS = """\
+ add video-zoom 0.25
= add video-zoom 0.25
- add video-zoom -0.25
0 set video-zoom 0 ; set video-pan-x 0 ; set video-pan-y 0
h script-message rr-help
q script-message rr-quit go
Q script-message rr-quit stop
"""

# Everything the window says, drawn over the picture: along the foot the
# place (and what in it to look at hardest), the frame shown and its time in
# the capture -- in the stills from the still's name (f<frame>.jpg), in
# motion from the playing time, counted on from the clip's first frame --
# and on a repaired frame how it was repaired, with COMBINED REPAIR and
# WHOLE PICTURE RE-ENCODED where so; the keys, for the first seconds and on
# h; in motion, the two pictures named and the timeline. The place's frames
# come from a JSON file (rr-data); the zoom and pan are left in another
# (rr-view) on q, Q or going on from the last still, for the next window.
OVERLAY = r"""
local options = require 'mp.options'
local utils = require 'mp.utils'
local opts = { mode = "motion", data = "", view = "", first = 0, count = 0, go = 0, stop = 0 }
options.read_options(opts, "rr")
local data = {}
local fh = io.open(opts.data, "r")
if fh then data = utils.parse_json(fh:read("*a")) or {}; fh:close() end
local frames = data.frames or {}
local FPS = 30000 / 1001
local KEYS = {
    stills = "Right/Space next still (after the last: the motion)   Left back   + - zoom   Alt+arrows pan   0 fit" ..
             "   q motion   Q stop   h keys",
    motion = "Space pause   . , a frame   r next repaired frame   [ ] speed   s full speed   d fields   + - zoom" ..
             "   0 fit   q next place   Q stop   h keys",
}
local help = true

local function hms(frame)
    local s = frame / FPS
    return string.format("%02d:%02d:%06.3f", math.floor(s / 3600), math.floor(s % 3600 / 60), s % 60)
end

-- The clip frame shown. With d each field is shown in turn, the second
-- half a frame on, so a frame runs from its own time to the next frame's:
-- a quarter frame added allows for the clip's millisecond timestamps,
-- either side of the frame's exact time.
local function clip_frame(t)
    t = t or mp.get_property_number("time-pos")
    return t and math.floor(t * FPS + 0.25)
end

local function box(x1, y1, x2, y2, colour)
    return string.format("\n{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\p1}m %d %d l %d %d l %d %d l %d %d{\\p0}",
                         colour, math.floor(x1), math.floor(y1), math.floor(x2), math.floor(y1),
                         math.floor(x2), math.floor(y2), math.floor(x1), math.floor(y2))
end

local function text(x, y, size, align, body)
    return string.format("\n{\\an%d\\pos(%d,%d)\\fs%d\\bord2\\shad0}%s", align, math.floor(x), math.floor(y),
                         math.floor(size), body)
end

-- The clip as a bar at the foot of the band: each repaired frame a tick,
-- orange where combined, red otherwise; the frame shown a taller white one.
local function timeline(w, top, bar, k)
    local left, right = 12, w - 12
    local step = (right - left) / math.max(1, opts.count)
    local out = box(left, top, right, top + bar, "505050")
    for key, f in pairs(frames) do
        local x = left + (tonumber(key) - opts.first) * step
        out = out .. box(x, top - 3, x + math.max(4, step), top + bar + 3, f.combined and "00A5FF" or "0000FF")
    end
    if k then
        local x = left + k * step
        out = out .. box(x, top - 6, x + math.max(3, step / 2), top + bar + 6, "FFFFFF")
    end
    return out
end

-- The window as wide as the screen allows, the picture at its full width
-- and the band for the text (video-margin-ratio-bottom) below it: sized
-- once, when the picture's size is first known.
local fitted = false
local function fit()
    local dw, dh = mp.get_property_number("dwidth"), mp.get_property_number("dheight")
    local sw, sh = mp.get_property_number("display-width"), mp.get_property_number("display-height")
    if fitted or not (dw and dh and sw and sh) or dw == 0 then return end
    fitted = true
    local r = mp.get_property_number("video-margin-ratio-bottom") or 0
    local w = math.floor(sw * 0.98)
    local h = math.floor(w * dh / dw / (1 - r))
    if h > sh * 0.9 then
        h = math.floor(sh * 0.9)
        w = math.floor(h * (1 - r) * dw / dh)
    end
    mp.set_property("geometry", string.format("%dx%d+%d+%d", w, h, math.floor((sw - w) / 2),
                                              math.floor((sh - h) / 2)))
end

-- All of it in the band below the picture, never over it (mpv keeps the
-- picture out of the band, zoomed too): in motion the two pictures named;
-- the place and frame; how a repaired frame was repaired, and its flags;
-- the keys; in motion the timeline at the foot. Each row keeps its place.
-- The capture's frame shown, and in motion its clip frame and the time
-- it was found from.
local function shown()
    if opts.mode == "stills" then
        return tonumber(string.match(mp.get_property("filename") or "", "f0*(%d+)")), nil, nil
    end
    local t = mp.get_property_number("time-pos")
    local k = clip_frame(t)
    return k and (opts.first + k), k, t
end

local function draw()
    local frame, k, t = shown()
    mp.msg.debug(string.format("frame shown: f%s at %s", tostring(frame), tostring(t)))
    local w, h = mp.get_osd_size()
    if not w or w == 0 then return end
    local top = h * (1 - (mp.get_property_number("video-margin-ratio-bottom") or 0))
    local size = math.max(12, math.floor((h - top) / (opts.mode == "motion" and 7 or 5.5)))
    local gap = math.floor(size * 1.15)
    local ass, extra, y = "", nil, top + 4
    if opts.mode == "stills" then
        extra = string.format("still %d of %d", (mp.get_property_number("playlist-pos") or 0) + 1,
                              mp.get_property_number("playlist-count") or 0)
    else
        extra = string.format("%.2fx%s", mp.get_property_number("speed") or 1,
                              mp.get_property_bool("pause") and "  paused" or "")
        ass = text(w / 4, y, size, 8, "AS CAPTURED") .. text(3 * w / 4, y, size, 8, "REPAIRED")
              .. timeline(w, h - math.floor(size / 2.5) - 10, math.floor(size / 2.5), k)
        y = y + gap
    end
    local place = (data.place or "") .. ((data.summary or "") ~= "" and ("  (" .. data.summary .. ")") or "")
    ass = ass .. text(12, y, size, 7, string.format("%s   f%s  %s   %s", place, frame or "-",
                                                    frame and hms(frame) or "", extra))
    local f = frame and frames[tostring(frame)]
    if f then
        ass = ass .. text(12, y + gap, size, 7, "{\\b1\\1c&H0000FF&}REPAIRED{\\b0\\1c&HFFFFFF&}  " .. f.how
                                                 .. ", " .. f.rows)
        if f.combined or f.whole then
            local flags = (f.combined and "{\\b1\\1c&H00A5FF&}COMBINED REPAIR: look closely   " or "")
            if f.whole then flags = flags .. "{\\b1\\1c&H00FFFF&}WHOLE PICTURE RE-ENCODED: look for softening" end
            ass = ass .. text(12, y + 2 * gap, size, 7, flags)
        end
    end
    if help then
        ass = ass .. text(12, y + 3 * gap, size * 0.7, 7, KEYS[opts.mode])
    end
    mp.set_osd_ass(w, h, ass)
end

mp.observe_property("dwidth", "number", function() fit(); draw() end)
for _, name in ipairs({"time-pos", "speed", "pause", "filename", "playlist-pos", "osd-dimensions"}) do
    mp.observe_property(name, "native", draw)
end
mp.register_event("file-loaded", draw)
mp.add_timeout(12, function() help = false; draw() end)
mp.register_script_message("rr-help", function() help = not help; draw() end)

local function leave(code)
    local out = io.open(opts.view, "w")
    if out then
        out:write(string.format("%s %s %s\n", mp.get_property("video-zoom"), mp.get_property("video-pan-x"),
                                mp.get_property("video-pan-y")))
        out:close()
    end
    mp.commandv("quit", tostring(code))
end

mp.register_script_message("rr-quit", function(how) leave(how == "stop" and opts.stop or opts.go) end)

-- The next still, or from the last on to the motion, as q goes.
mp.register_script_message("rr-next", function()
    if (mp.get_property_number("playlist-pos") or 0) < (mp.get_property_number("playlist-count") or 1) - 1 then
        mp.command("playlist-next")
    else
        leave(opts.go)
    end
end)

-- The next repaired frame after the one shown (from the last, the first), paused on.
mp.register_script_message("rr-jump", function()
    local k, after, first = clip_frame() or -1, nil, nil
    for key in pairs(frames) do
        local j = tonumber(key) - opts.first
        if j > k and (not after or j < after) then after = j end
        if not first or j < first then first = j end
    end
    local target = after or first
    if target then
        mp.set_property_bool("pause", true)
        -- An exact seek shows the first frame at or after the time: aim just before this one starts.
        mp.commandv("seek", tostring((target - 0.1) / FPS), "absolute+exact")
    end
end)
"""


def say(*args) -> None:
    print(*args, flush=True)


class Refused(Exception):
    """The review cannot start as asked."""


def hms(frame: int) -> str:
    s = frame * 1001 / 30000
    return f"{int(s // 3600):02d}:{int(s % 3600 // 60):02d}:{s % 60:06.3f}"


def find_record(work: str, tape: str | None) -> tuple[str, str]:
    """The artifacts folder and repaired DV of the tape in the work folder
    with its repairs written and not yet copied back (or the one named)."""
    found = []
    for path in sorted(glob.glob(os.path.join(glob.escape(work), "*", STATE))):
        with open(path, encoding="utf-8") as fh:
            state = json.load(fh)
        folder = os.path.dirname(path)
        if state.get("stage") in WRITTEN and (tape is None or os.path.basename(folder) == tape):
            found.append((os.path.basename(folder), os.path.join(folder, state["artifacts"]),
                          os.path.join(folder, state["out"])))
    if not found:
        raise Refused(f"no tape in {work} has repairs written and waiting to be copied back"
                      + (f" by the name {tape}" if tape else "")
                      + ": name the artifacts folder (<capture>.dv-repair_<time>)")
    if len(found) > 1:
        raise Refused("several tapes have repairs waiting; choose one with --tape:\n   "
                      + "\n   ".join(name for name, _, _ in found))
    return found[0][1], found[0][2]


def load(record_dir: str, dv: str | None) -> tuple[dict, str]:
    """The record, and the repaired DV checked to be the one it made: its
    size, and every repaired frame as the record has it."""
    try:
        with open(os.path.join(record_dir, RECORD), encoding="utf-8") as fh:
            record = json.load(fh)
    except (OSError, ValueError) as exc:
        raise Refused(f"{record_dir} holds no repair record ({exc})") from exc
    dv = dv or os.path.join(os.path.dirname(os.path.abspath(record_dir)), record["output"]["name"])
    if not os.path.isfile(dv):
        raise Refused(f"the repaired DV is not beside its record: {dv} (name it with --dv)")
    if os.path.getsize(dv) != record["output"]["size"]:
        raise Refused(f"{dv} is not the size this record made ({record['output']['size']} bytes)")
    size = record["frame_bytes"]
    with open(dv, "rb") as fh:
        for f in record["frames"]:
            fh.seek(f["frame"] * size)
            if hashlib.sha256(fh.read(size)).hexdigest() != f["repaired_sha256"]:
                raise Refused(f"f{f['frame']} in {dv} is not the frame this record repaired: "
                              "is the record that DV's, and the DV not backed out?")
    return record, dv


def places(frames: list[int], gap: int) -> list[list[int]]:
    """The repaired frames, those within `gap` of each other together."""
    out: list[list[int]] = []
    for f in sorted(frames):
        if out and f - out[-1][-1] <= gap:
            out[-1].append(f)
        else:
            out.append([f])
    return out


def write_clips(dv: str, record_dir: str, by_frame: dict[int, dict], first: int, last: int,
                size: int, captured: str, repaired: str) -> None:
    """Frames first..last of the repaired DV, and the same with each
    repaired frame put back as captured from original/."""
    with open(dv, "rb") as src, open(captured, "wb") as cap, open(repaired, "wb") as rep:
        src.seek(first * size)
        for n in range(first, last + 1):
            data = src.read(size)
            rep.write(data)
            if n in by_frame:
                with open(os.path.join(record_dir, by_frame[n]["original"]), "rb") as fh:
                    data = fh.read()
            cap.write(data)


def spans(rows: list[list[int]], gap: int = 2) -> list[tuple[int, int]]:
    """The rows a repair changed as a few spans: runs `gap` rows apart or
    less joined, a field's every other line one span."""
    out: list[list[int]] = []
    for a, b in sorted(rows):
        if out and a - out[-1][1] <= gap:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return [(a, b) for a, b in out]


def side_by_side(captured: str, repaired: str, out: str, marks: dict[int, tuple[list[tuple[int, int]], str]]) -> None:
    """The two clips side by side, losslessly, still interlaced bottom
    field first: hstack drops the field order, so it is set again on the
    frames (setfield) and the stream (-field_order), and FFV1 version 3
    (-level 3) keeps it in each frame. In the gap between them, on each
    clip frame of `marks` ({clip frame: (row spans, colour)}), its rows."""
    boxes = "".join(f",drawbox=x=720:y={a}:w={SPLIT}:h={b - a + 1}:color={colour}:t=fill:enable='eq(n,{k})'"
                    for k, (rows, colour) in sorted(marks.items()) for a, b in rows)
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", captured, "-i", repaired, "-filter_complex",
                    f"[0:v]pad=iw+{SPLIT}:ih[a];[a][1:v]hstack=inputs=2{boxes},setfield=bff[v]", "-map", "[v]",
                    "-c:v", "ffv1", "-level", "3", "-field_order", "bb", "-an", "-y", out], check=True)


def combined(entry: dict) -> bool:
    return len(entry.get("findings", [])) > 1


def whole(entry: dict) -> bool:
    return entry.get("segments_kept", 1) == 0


def rows_said(rows: list[list[int]]) -> str:
    return f"rows {min(a for a, _ in rows)}-{max(b for _, b in rows)}" if rows else "no rows"


def play(argv: list[str], view: list[str], number: int, view_file: str) -> tuple[bool, list[str]]:
    """Run mpv; whether q let the review go on (Q stops it), and the zoom
    and pan it was left at. mpv ending any other way -- its window closed,
    or what it was given not shown -- leaves the place not reviewed."""
    with contextlib.suppress(FileNotFoundError):
        os.remove(view_file)
    status = subprocess.run(["mpv", *view, *argv]).returncode
    if status not in (NEXT, STOP):
        raise Refused(f"mpv ended without q or Q (status {status}: its window closed?), so place "
                      f"{number} is not reviewed; --start {number} takes the review up there")
    with contextlib.suppress(OSError, ValueError):
        with open(view_file, encoding="utf-8") as fh:
            zoom, x, y = (float(v) for v in fh.read().split())
        view = [f"--video-zoom={zoom:g}", f"--video-pan-x={x:g}", f"--video-pan-y={y:g}"]
    return status == NEXT, view


def place_data(place: str, group: list[int], by_frame: dict[int, dict]) -> dict:
    """What a window says of a place and each of its repaired frames."""
    said = [f"{n} combined" for n in [sum(combined(by_frame[f]) for f in group)] if n]
    said += [f"{n} whole picture re-encoded" for n in [sum(whole(by_frame[f]) for f in group)] if n]
    # The record's `how` goes on to name the rows the findings share; the rows said here are all of them.
    return {"place": place, "summary": ", ".join(said),
            "frames": {str(f): {"how": by_frame[f]["how"].split(";")[0], "rows": rows_said(by_frame[f]["rows"]),
                                "combined": combined(by_frame[f]), "whole": whole(by_frame[f])} for f in group}}


def review(record_dir: str, dv: str | None, speed: float, lead: float, start: int,
           stills: bool, motion: bool, log=say) -> int:
    record, dv = load(record_dir, dv)
    size = record["frame_bytes"]
    total = os.path.getsize(dv) // size
    by_frame = {f["frame"]: f for f in record["frames"]}
    groups = places(list(by_frame), round(GAP_SECONDS * 30000 / 1001))
    if not groups:
        log(f"{record_dir}: no frames were repaired.")
        return 0
    if not 1 <= start <= len(groups):
        raise Refused(f"--start must be 1 to {len(groups)}")
    pad = round(lead * 30000 / 1001)
    numbered = [(number, group, place_data(f"place {number} of {len(groups)}", group, by_frame))
                for number, group in enumerate(groups, 1)]
    closely = [f"place {number} ({hms(group[0])})" for number, group, data in numbered if data["summary"]]
    log(f"{os.path.basename(dv)}: {len(by_frame)} repaired frame(s) in {len(groups)} place(s)"
        + (f"; look closest at {' and '.join(closely)}." if closely else "."))
    log("Each window shows its keys at first (h shows them again); q goes on, Q stops.")
    stills_view: list[str] = []
    motion_view: list[str] = []
    with tempfile.TemporaryDirectory(prefix="review_repairs_") as tmp:
        overlay, data_file, view_file = (os.path.join(tmp, name) for name in ("overlay.lua", "place.json", "view"))
        with open(overlay, "w", encoding="utf-8") as fh:
            fh.write(OVERLAY)
        keys = {}
        for mode, text in (("stills", STILLS_KEYS), ("motion", MOTION_KEYS.format(speed=speed))):
            keys[mode] = os.path.join(tmp, f"{mode}.conf")
            with open(keys[mode], "w", encoding="utf-8") as fh:
                fh.write(text + VIEW_KEYS)
        # Quiet: the windows say what matters; only mpv's errors reach the terminal.
        common = ["--keep-open=yes", "--osc=no", "--osd-level=0", "--autofit=98%", "--video-align-y=-1", "--quiet",
                  "--msg-level=all=error", f"--script={overlay}"]
        opts = f"rr-data={data_file},rr-view={view_file},rr-go={NEXT},rr-stop={STOP}"
        for number, group, data in numbered:
            if number < start:
                continue
            first, last = max(0, group[0] - pad), min(total - 1, group[-1] + pad)
            place = data["place"]
            span = f"at {hms(group[0])}" if len(group) == 1 else f"{hms(group[0])} to {hms(group[-1])}"
            log(f"{place.capitalize()} {span}: {len(group)} frame(s)"
                + (f" -- {data['summary']}" if data["summary"] else ""))
            with open(data_file, "w", encoding="utf-8") as fh:
                json.dump(data, fh)
            if stills:
                shown = [os.path.join(record_dir, by_frame[f]["still"]) for f in group]
                missing = [p for p in shown if not os.path.isfile(p)]
                for path in missing:
                    log(f"   [WARN] still missing: {path}")
                shown = [p for p in shown if p not in missing]
                if shown:
                    going, stills_view = play(
                        [f"--input-conf={keys['stills']}", "--image-display-duration=inf", *common,
                         f"--video-margin-ratio-bottom={BAND['stills']}",
                         f"--script-opts=rr-mode=stills,{opts}", f"--title=Repairs {place}: stills", *shown],
                        stills_view, number, view_file)
                    if not going:
                        log(f"Stopped at {place}; --start {number} takes it up there.")
                        return 0
            if motion:
                captured, repaired_clip, clip = (os.path.join(tmp, name) for name in
                                                 ("captured.dv", "repaired.dv", "side_by_side.mkv"))
                write_clips(dv, record_dir, by_frame, first, last, size, captured, repaired_clip)
                side_by_side(captured, repaired_clip, clip, {
                    f - first: (spans(by_frame[f]["rows"]), "orange" if combined(by_frame[f]) else "red")
                    for f in group})
                going, motion_view = play(
                    [f"--input-conf={keys['motion']}", "--pause=no", f"--speed={speed}", "--loop-file=inf",
                     "--hr-seek=yes", *common, f"--video-margin-ratio-bottom={BAND['motion']}",
                     f"--script-opts=rr-mode=motion,{opts},rr-first={first},rr-count={last - first + 1}",
                     f"--title=Repairs {place}: as captured | repaired", clip], motion_view, number, view_file)
                for path in (captured, repaired_clip, clip):
                    os.remove(path)
                if not going:
                    log(f"Stopped at {place}; --start {number} takes it up there.")
                    return 0
    log(f"\nReview finished: {len(groups)} place{'s' if len(groups) != 1 else ''} shown.")
    for line in next_steps(record_dir):
        log(line)
    return 0


def next_steps(record_dir: str) -> list[str]:
    """What to do with what was shown: a verified repair waiting in the work
    folder is archived -- apply_repairs.py's own steps -- or redone."""
    record_dir = os.path.abspath(record_dir)
    folder = os.path.dirname(record_dir)
    if not os.path.isfile(os.path.join(folder, STATE)):
        return ["This repair is not waiting in the work folder: there is nothing to copy back."]
    sys.path.insert(0, HERE)
    import apply_repairs as A                    # noqa: E402 -- only for a repair waiting to be archived
    t = A.Tape(os.path.dirname(folder), os.path.basename(folder))
    if t.state.get("artifacts") != os.path.basename(record_dir):
        return ["This record is not the repair waiting in the work folder: there is nothing to copy back."]
    # A repair session's work folder (<session>/work/<tape>): its own steps,
    # its copy_back.sh and session return, never a plain copy and `run`.
    session = os.path.dirname(os.path.dirname(folder))
    if os.path.basename(os.path.dirname(folder)) == A.SESSION_WORK and os.path.isfile(
            os.path.join(session, A.P.SESSION)):
        s = A.load_session(session)
        if t.stage != "verified":
            command = ["python3", os.path.relpath(os.path.join(HERE, "apply_repairs.py")), "session", "run",
                       "--session", s["folder"]]
            return [f"The repaired copy is {t.stage or 'begun'}, not verified: finish the repair before copying "
                    "it back:", f"   {shlex.join(command)}"]
        return ["", "If all repairs look good, copy them to the archive drive with the session's script:", ""] + \
            A.session_copy_steps(t, s, 1) + [
            "", "If a repair needs changes, keep the working files. Update its verdict in the session's",
            "preview page, then plan and run the session again."]
    if t.stage != "verified":
        command = ["python3", os.path.relpath(os.path.join(HERE, "apply_repairs.py")), "run", *A.run_options(t),
                   "--tape", t.tape]
        return [f"The repaired copy is {t.stage or 'begun'}, not verified: finish the repair before copying it back:",
                f"   {shlex.join(command)}"]
    return ["", "If all repairs look good, copy them to the archive drive:", ""] + A.archive_steps(t, 1) + [
        "", "If a repair needs changes, keep the working files. Update its verdict",
        "in the preview page, then plan and run the repair again."]


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    p.add_argument("record", nargs="?", help="the artifacts folder (<capture>.dv-repair_<time>); "
                                             "default: the tape waiting in the work folder")
    p.add_argument("--dv", help="the repaired DV (default: beside the artifacts folder, as the record names it)")
    p.add_argument("--work", default=DEFAULT_WORK, help=f"the work folder (default: {DEFAULT_WORK})")
    p.add_argument("--tape", help="the tape in the work folder, where several wait")
    p.add_argument("--speed", type=float, default=0.2, help="motion speed (default: 0.2)")
    p.add_argument("--lead", type=float, default=1.0, help="seconds shown before and after a place (default: 1)")
    p.add_argument("--start", type=int, default=1, help="begin at this place (default: 1)")
    only = p.add_mutually_exclusive_group()
    only.add_argument("--stills-only", action="store_true", help="the stills alone")
    only.add_argument("--motion-only", action="store_true", help="the motion alone")
    args = p.parse_args(argv)
    if args.speed <= 0 or args.lead < 0:
        p.error("--speed must be above 0 and --lead not below it")
    required = ["mpv"]
    if not args.stills_only:
        required.append("ffmpeg")
    for tool in required:
        if not shutil.which(tool):
            print(f"[ERROR] review_repairs.py needs {tool}", file=sys.stderr)
            return 2
    try:
        record_dir, dv = (args.record, None) if args.record else find_record(
            os.path.abspath(os.path.expanduser(args.work)), args.tape)
        return review(record_dir, args.dv or dv, args.speed, args.lead, args.start,
                      stills=not args.motion_only, motion=not args.stills_only)
    except KeyboardInterrupt:
        print("\nStopped.", file=sys.stderr)
        return 130
    except (Refused, subprocess.CalledProcessError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
