#!/usr/bin/env python3
"""Where a file made from a source -- an enhanced, upscaled or re-encoded copy
of a DVD transfer or a DV capture -- shows its source's pictures.

Such a file keeps its source's pictures in order, so a time t in it is the
time shift + rate * t in the source, each measured, as blink_compare.sh and
mpv measure them, from the file's container start. The shift is where its
first picture sits on the source's timeline: for a DVD transfer whose audio
starts before its picture, the 70-330 ms by which the picture starts late,
which an encode that begins on the first picture does not keep. The rate is
1 to within the container's timestamp rounding (59.94 written as 2997/50
runs 1 ppm slow). Neither is assumed: some encodes start a picture or two
late, so both are measured, by matching the two files' pictures at several
places along them, and a file that does not follow its source on one
straight line is refused.

A file's source is found from the run that made it -- among the sources its
run.json lists, with the file in the run's videos/ folder -- or else among
the media one or two folders up (enhanced/ or enhanced/ai/ beside the
captures), as the one whose name it extends: <source stem>_<what was done>.
A repair keeps its input's pictures and timing, so <stem>_repaired is the
source of a copy named for <stem> when <stem> itself is no longer there.
"""
from __future__ import annotations

import datetime
import hashlib
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
from fractions import Fraction

__version__ = "1.0.0"

USAGE = """Usage:
  derivative_timeline.py source FILE
  derivative_timeline.py measure FILE [SOURCE]

Description:
  Where a file made from a source -- an enhanced, upscaled or re-encoded copy
  of a DVD transfer or a DV capture -- shows its source's pictures: a time t
  in it is the time shift + rate * t in the source, both measured from each
  file's container start.

  source   Prints the file FILE was made from: one its run's run.json lists,
           or a media file one or two folders up, whose name FILE's extends
           (<stem>_repaired standing for <stem>). Prints nothing, with exit
           status 1, when there is none.
  measure  Prints, as JSON, the shift and rate that place FILE's pictures on
           SOURCE (by default the one `source` finds), measured by matching
           the two files' pictures at three places along them (about 10 s).
           Exit status 1, and why on stderr, when FILE does not follow SOURCE.
           Needs ffmpeg, ffprobe and NumPy (python3-numpy).

Options:
  -h, --help     Show this help and exit.
  -V, --version  Show the version and exit."""

REQUIRED_TOOLS = ("ffmpeg", "ffprobe")
MEDIA = {".dv", ".avi", ".mpg", ".mpeg", ".vob", ".mkv", ".mp4", ".m4v", ".mov", ".m2ts", ".mts", ".ts"}
REPAIRED = "_repaired"          # apply_repairs.py's output: <input stem>_repaired
WIDTH, HEIGHT = 96, 64          # pictures are compared shrunk to this, in grey
PREROLL = 15.0                  # seconds decoded before a window, as blink_compare.sh does
PLACES = (0.1, 0.5, 0.9, 0.3, 0.7, 0.2, 0.8)   # fractions of the length tried until three match
NEEDED = 3
AGREE = 2 / 3                   # of a window's pictures that must find their match at one shift
TOLERANCE = 0.002               # seconds: pictures of a window agree, and each place keeps to the line


def name_key(path: str) -> str:
    """A file's stem with spaces, & and the like as _, as the AI runs name
    their outputs (20030402 SCHOOL CONCERT HQ_trimmed -> 20030402_SCHOOL_CONCERT_HQ_trimmed)."""
    return re.sub(r"[^0-9A-Za-z-]+", "_", os.path.splitext(os.path.basename(path))[0])


def run_sources(run_json: str) -> list[str]:
    try:
        with open(run_json, encoding="utf-8") as fh:
            listed = json.load(fh).get("sources") or []
    except (OSError, ValueError, AttributeError):
        return []
    return [s for s in listed if isinstance(s, str)]


def source_of(path: str) -> str | None:
    """The file `path` was made from, or None."""
    real = os.path.realpath(path)
    folder = os.path.dirname(real)
    up = os.path.dirname(folder)
    candidates = run_sources(os.path.join(folder, "run.json")) + run_sources(os.path.join(up, "run.json"))
    for media_dir in (up, os.path.dirname(up)):
        try:
            candidates += [os.path.join(media_dir, n) for n in sorted(os.listdir(media_dir))
                           if os.path.splitext(n)[1].lower() in MEDIA]
        except OSError:
            pass
    key = name_key(real) + "_"
    best, best_rank = None, (-1, False)
    for c in candidates:
        k = name_key(c)
        # The longest name extended wins; at equal length the file itself
        # beats a repair of it.
        stems = [(k, True)] + ([(k.removesuffix(REPAIRED), False)] if k.endswith(REPAIRED) else [])
        for stem, exact in stems:
            rank = (len(stem), exact)
            if key.startswith(stem + "_") and rank > best_rank and os.path.isfile(c) \
                    and os.path.realpath(c) != real:
                best, best_rank = c, rank
    return best


def probe(path: str) -> dict:
    """{"start", "duration", "rate"} of a file's container and picture."""
    r = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                        "format=start_time,duration:stream=r_frame_rate", "-of", "json", path],
                       capture_output=True, text=True)
    try:
        data = json.loads(r.stdout)
        fmt, stream = data.get("format") or {}, (data.get("streams") or [{}])[0]
        return {"start": float(fmt.get("start_time") or 0), "duration": float(fmt["duration"]),
                "rate": Fraction(stream["r_frame_rate"])}
    except (ValueError, KeyError, IndexError, ZeroDivisionError) as exc:
        raise ValueError(f"{path} could not be probed ({exc})") from exc


def pictures(path: str, start: float, centre: float, half: float, fields: bool):
    """(times, pictures) of `path` within `half` seconds of `centre`, times
    from its container start; with `fields`, an interlaced picture shown one
    field at a time, as a 59.94p encode of it shows it."""
    import numpy as np
    vf = (("bwdif=mode=send_field:deint=all," if fields else "")
          + f"select='between(t,{start + centre - half:.6f},{start + centre + half:.6f})',"
          f"scale={WIDTH}:{HEIGHT}:flags=area,format=gray,showinfo")
    seek = max(0.0, centre - PREROLL)
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "info", "-ss", f"{seek:.6f}", "-copyts",
                        "-t", f"{centre - seek + half + 1.0:.6f}", "-i", path,
                        "-an", "-vf", vf, "-vsync", "vfr", "-f", "rawvideo", "-"], capture_output=True)
    # showinfo's pts_time has six significant digits, 10 ms past 1000 s; pts * time_base is exact.
    err = r.stderr.decode(errors="replace")
    base = re.search(r"config in time_base:\s*(\d+)/(\d+)", err)
    if not base:
        return [], np.empty((0, HEIGHT, WIDTH), np.float32)
    num, den = map(int, base.groups())
    times = [int(p) * num / den - start for p in re.findall(r"\bpts:\s*(-?\d+)", err)]
    frames = np.frombuffer(r.stdout, np.uint8)
    frames = frames[:len(frames) // (WIDTH * HEIGHT) * WIDTH * HEIGHT].reshape(-1, HEIGHT, WIDTH)
    n = min(len(times), len(frames))
    return times[:n], frames[:n].astype(np.float32)


def shift_at(source: str, derivative: str, src: dict, der: dict, t: float, fields: bool) -> float | None:
    """source time - derivative time of the pictures they share near t, or
    None where too few of them agree on one (a still or blank stretch)."""
    import numpy as np
    s_times, s_pics = pictures(source, src["start"], t, 0.5, fields)
    d_times, d_pics = pictures(derivative, der["start"], t, 1.5, False)
    if not s_times or not d_times:
        return None
    shifts = [s - d_times[int(np.abs(d_pics - pic).mean(axis=(1, 2)).argmin())]
              for s, pic in zip(s_times, s_pics)]
    best = max(shifts, key=lambda x: sum(abs(y - x) <= TOLERANCE for y in shifts))
    agree = [y for y in shifts if abs(y - best) <= TOLERANCE]
    return statistics.median(agree) if len(agree) >= AGREE * len(shifts) else None


def stamp(path: str) -> list[int]:
    """What any rewrite of a file changes, even one that keeps its size and
    modification time: [size, modification time, status-change time], ns."""
    st = os.stat(path)
    return [st.st_size, st.st_mtime_ns, st.st_ctime_ns]


def identity(path: str) -> dict:
    """The timeline of a file that is its own source."""
    return {"file": path, "size": os.path.getsize(path), "source": path,
            "source_size": os.path.getsize(path), "shift": 0.0, "rate": 1.0}


def current(timeline: object, path: str, source: str) -> bool:
    """Whether a timeline measured earlier still describes `path` on `source`:
    neither file has been written, renamed over or had its times set since
    (a re-encode can keep a file's size, and a copy its modification time)."""
    try:
        return (isinstance(timeline, dict) and timeline.get("measured_by") == f"derivative_timeline.py {__version__}"
                and timeline.get("file") == path and timeline.get("stamp") == stamp(path)
                and timeline.get("source") == source and timeline.get("source_stamp") == stamp(source))
    except OSError:
        return False


def cached_measure(source: str, derivative: str) -> dict:
    """Reuse unchanged measurements across disposable comparison sessions.

    Only measured timeline metadata is cached, never playback positions or
    calibration edits. Unavailable/corrupt caches fall back to measurement.
    """
    root = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"),
                        "video-preservation-tools", "derivative-timelines")
    key = hashlib.sha256(json.dumps([source, derivative]).encode()).hexdigest()
    path = os.path.join(root, key + ".json")
    try:
        with open(path, encoding="utf-8") as fh:
            held = json.load(fh)
        if current(held, derivative, source):
            return held
    except (OSError, ValueError, TypeError):
        pass
    print(f"  Measuring where {os.path.basename(derivative)} sits on {os.path.basename(source)} ...", flush=True)
    result = measure(source, derivative)
    tmp = None
    try:
        os.makedirs(root, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=root,
                                         prefix=".timeline-", delete=False) as fh:
            tmp = fh.name
            json.dump(result, fh)
            fh.write("\n")
        os.replace(tmp, path)
    except OSError:
        pass  # Cache permissions or full storage must not break comparison.
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass
    return result


def measure(source: str, derivative: str) -> dict:
    """The timeline of `derivative` on `source`; ValueError when it does not
    follow it."""
    missing = [t for t in REQUIRED_TOOLS if shutil.which(t) is None]
    if missing:
        raise ValueError(f"{' and '.join(missing)} not found, so where a copy sits on its source cannot be measured")
    try:
        import numpy as np
    except ImportError:
        raise ValueError("NumPy (python3-numpy) is not installed, so where a copy sits on its source cannot be "
                         "measured") from None
    stamps = stamp(derivative), stamp(source)          # as measured: a change while measuring is a change
    src, der = probe(source), probe(derivative)
    ratio = der["rate"] / src["rate"]
    if abs(ratio - 2) < Fraction(1, 100):
        fields = True                       # a 59.94p encode of interlaced 29.97: one picture per field
    elif abs(ratio - 1) < Fraction(1, 100):
        fields = False
    else:
        raise ValueError(f"{os.path.basename(derivative)} runs at {float(der['rate']):.3f} fps, which is not "
                         f"one or two pictures to each of {os.path.basename(source)}'s {float(src['rate']):.3f}")
    length = min(src["duration"], der["duration"])
    places = []
    for fraction in PLACES:
        t = round(fraction * length, 3)
        found = shift_at(source, derivative, src, der, t, fields)
        if found is not None:
            places.append((t, found))
        if len(places) == NEEDED:
            break
    name, of = os.path.basename(derivative), os.path.basename(source)
    if len(places) < NEEDED:
        raise ValueError(f"{name} matched {of} at {len(places)} of {len(PLACES)} places; it is not a copy of "
                         f"it, or not of all of it")
    times, shifts = np.array([p[0] for p in places]), np.array([p[1] for p in places])
    slope, at_zero = np.polyfit(times, shifts, 1)
    worst = float(np.max(np.abs(shifts - (at_zero + slope * times))))
    if worst > TOLERANCE:
        raise ValueError(f"{name} does not follow {of} on one straight line (a place is {worst * 1000:.1f} ms "
                         f"off it: a picture dropped or repeated between "
                         + ", ".join(f"{t:.0f} s ({s:+.4f})" for t, s in places) + ")")
    return {"file": derivative, "size": stamps[0][0], "stamp": stamps[0], "source": source,
            "source_size": stamps[1][0], "source_stamp": stamps[1], "shift": round(float(at_zero), 6),
            "rate": round(1 + float(slope), 9), "length": round(der["duration"], 3),
            "places": [[t, round(s, 6)] for t, s in places],
            "measured_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "measured_by": f"derivative_timeline.py {__version__}"}


def describe(timeline: dict) -> str:
    """One line: where a file's pictures sit on its source."""
    drift = (timeline["rate"] - 1) * timeline.get("length", 0)
    return (f"{os.path.basename(timeline['file'])} is {os.path.basename(timeline['source'])} "
            f"from {timeline['shift']:+.6f} s" + (f", {drift * 1000:+.1f} ms more by its end" if abs(drift) >= 0.0005 else ""))


def main(argv: list[str]) -> int:
    if argv[:1] in (["-h"], ["--help"]):
        print(USAGE)
        return 0
    if argv[:1] in (["-V"], ["--version"]):
        print(f"derivative_timeline.py {__version__}")
        return 0
    if len(argv) == 2 and argv[0] == "source":
        found = source_of(argv[1])
        if found:
            print(found)
        return 0 if found else 1
    if len(argv) in (2, 3) and argv[0] == "measure":
        source = argv[2] if len(argv) == 3 else source_of(argv[1])
        if not source:
            print(f"[ERROR] No source found for {argv[1]}; name it.", file=sys.stderr)
            return 1
        try:
            print(json.dumps(measure(source, argv[1]), indent=2))
        except (OSError, ValueError) as exc:
            print(f"[ERROR] {exc}", file=sys.stderr)
            return 1
        return 0
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
