#!/usr/bin/env python3
"""Find where picture frames are not consecutive in a DV capture, from the
frame counter in its video blocks.

A camcorder numbers the frames it sends: the low four bits of the first byte of
each video DIF block count 0 to 11, one step per frame. Copying DV packets
leaves the counter alone, and so does FFmpeg's DV muxer, which rewrites only the
audio, subcode and VAUX blocks. So a frame lost after the camcorder sent it
leaves a step other than 1, and nothing else is needed to see it: no earlier
file, no second capture.

A break is a place to look at, not a verdict. FFmpeg's DV muxer drops a picture
when the audio it is given runs short, which leaves steps of 2 at a regular
spacing and exits 0. A deck or a FireWire transfer skips frames at damage on the
tape or at a dropped packet, which leaves steps of any size where the capture
log reports a damaged frame. The counter cannot tell these apart.

The counter wraps at 12, so a gap of an exact multiple of 12 frames does not
show. DV written by FFmpeg's dvvideo encoder has no counter at all: such a file
is reported as not checked, never as clean.

What was read and how far to trust it are kept apart. Every step other than 1 is
reported, whether or not the file shows a counter; a file shows one only when at
least 90% of its steps are 1, so one frame, or a clip too short to reach that
across a break, is not checked. A value above 11 is not a count: such a frame is
named, and the next count is compared across it.
"""
from __future__ import annotations

import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
from dv_audio_drift import DIF, FRAME_SECONDS, frames_of, hms  # noqa: E402

__version__ = "1.0.0"

COUNTER_AT = 7 * DIF        # block 7 of sequence 0, the first video block
CYCLE = 12
COUNTED = 0.9               # steps of 1 that show the file has a counter at all
SHOWN = 5                   # steps listed in the text for a file with no confirmed counter

USAGE = """Usage:
  audit_dv_frames.py [--json] [--] FILE...

Description:
  Report where the frame counter in a DV file's video blocks skips, which shows
  where frames are not consecutive as the camcorder sent them. Nothing is
  decoded and no other file is needed. A raw DV file is read directly, about 2
  to 4 minutes for a two-hour tape; any other container is read through ffmpeg.

  A break is a place to look at, not a verdict: FFmpeg's DV muxer drops single
  frames at a regular spacing, and a deck or FireWire transfer skips frames at
  tape damage. A gap of an exact multiple of 12 frames does not show.

Options:
  --json         Write one JSON object per file instead of text.
  -h, --help     Show this help and exit.
  -V, --version  Show the version and exit.

Exit status:
  0  every file has a counter and it never breaks
  1  a file has a break, has frames with no readable count, shows no counter
     that can be trusted, or could not be read
  2  usage error

Dependencies:
  python3; ffmpeg and ffprobe for any file that is not raw DV"""


def audit(path):
    """Everything read from one file's frame counter. `breaks` holds each step
    other than 1, at the frame after the gap; `unreadable` the frames holding no
    count; `counter` whether the file shows a counter at all, judged from
    `consecutive` of its `steps`."""
    total = steps = consecutive = 0
    last_value = last_frame = None
    breaks, unreadable = [], []
    seconds = FRAME_SECONDS[60]
    for frame, size in frames_of(path):
        seconds = FRAME_SECONDS[50 if size == 144000 else 60]
        value = frame[COUNTER_AT] & 0x0F
        if value >= CYCLE:
            unreadable.append(total)
        else:
            if last_value is not None:
                step = (value - last_value - (total - last_frame - 1)) % CYCLE
                steps += 1
                if step == 1:
                    consecutive += 1
                else:
                    breaks.append({"frame": total, "time": hms(float(total * seconds)), "step": step})
            last_value, last_frame = value, total
        total += 1
    if not total:
        return {"file": path, "frames": 0, "error": "no DV frames"}
    counter = consecutive > 0 and consecutive >= COUNTED * (total - 1)
    return {"file": path, "frames": total, "counter": counter, "steps": steps, "consecutive": consecutive,
            "breaks": breaks, "unreadable": unreadable}


def skipped(step):
    if step == 0:
        return "the same count twice: a repeat, or 11 frames skipped"
    gap = step - 1
    return f"{gap} frame{'s' if gap != 1 else ''} skipped"


def step_line(b):
    return f"    frame {b['frame']:7d}  {b['time']}  step {b['step']}: {skipped(b['step'])}"


def no_counter(r):
    if r["frames"] == 1:
        return "one frame has no step to read"
    if not r["consecutive"]:
        return f"no frame counter in {r['frames']} frames"
    return f"no counter confirmed: {r['consecutive']} of {r['steps']} steps are 1"


def report(r):
    if r.get("error"):
        return f"  {r['error']} ({r['frames']} frames)"
    breaks, unreadable = r["breaks"], r["unreadable"]
    if r["counter"]:
        if not breaks and not unreadable:
            return f"  {r['frames']} frames, consecutive"
        lines = [f"  {r['frames']} frames, {len(breaks)} break(s) in the frame counter:"]
        lines += [step_line(b) for b in breaks]
    else:
        lines = [f"  not checked: {no_counter(r)}"]
        if breaks:
            lines.append("    steps read, which may not be real breaks:")
            lines += [step_line(b) for b in breaks[:SHOWN]]
        if len(breaks) > SHOWN:
            lines.append(f"    ... and {len(breaks) - SHOWN} more")
    if 0 < len(unreadable) < r["frames"]:
        lines.append(f"    {len(unreadable)} frame(s) with no readable count, the first at frame {unreadable[0]}")
    return "\n".join(lines)


def main(argv):
    if argv[:1] in (["-h"], ["--help"]):
        print(USAGE)
        return 0
    if argv[:1] in (["-V"], ["--version"]):
        print(f"audit_dv_frames.py {__version__}")
        return 0
    as_json = argv[:1] == ["--json"]
    paths = argv[1:] if as_json else argv
    literal = []
    if "--" in paths:                           # everything after "--" is a file, whatever its name
        at = paths.index("--")
        paths, literal = paths[:at], paths[at + 1:]
    for p in paths:
        if p.startswith("-"):
            print(f"[ERROR] unknown option: {p}", file=sys.stderr)
            print("Try 'audit_dv_frames.py --help' for more information.", file=sys.stderr)
            return 2
    paths = paths + literal
    if not paths:
        print(USAGE, file=sys.stderr)
        return 2
    status = 0
    for path in paths:
        try:
            r = audit(path)
        except (OSError, RuntimeError) as exc:
            r = {"file": path, "frames": 0, "error": str(exc)}
        status |= bool(r.get("error") or r["breaks"] or r["unreadable"] or not r["counter"])
        print(json.dumps(r) if as_json else f"{path}\n{report(r)}", flush=True)
    return 1 if status else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
