#!/usr/bin/env python3
"""Render the frames around each dropped frame so the loss can be seen.

check_capture_alignment.py --exhaustive reports which capture frames are absent
from a derived DV. That is a table of numbers; this turns it into pictures,
showing the run of frames the missing one belongs to so its impact on the video
can be judged by eye.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

__version__ = "1.0.0"

FRAME_BYTES_DEFAULT = 120000


def non_negative(text):
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError(f"must be zero or greater, got {value}")
    return value


def positive_number(text):
    value = float(text)
    if value <= 0:
        raise argparse.ArgumentTypeError(f"must be greater than zero, got {value}")
    return value


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="render_dropped_frames.py",
        description="Render the frames around each dropped frame as PNGs.",
        epilog="""\
The frame that was dropped exists only in the capture, so the capture is what
gets read. Extracting one exact frame from a large OpenDML AVI is not reliable
with -ss seeking, and its idx1 index covers only the first RIFF segment, so the
capture is instead read in ONE sequential pass with every event's window
collected on the way through. A two-hour capture is therefore read once, not
once per event.

--reference takes a complete raw DV covering the same frames instead. Raw DV is
a fixed number of bytes per frame, so a frame is a byte offset and no pass is
needed. Use it when a verified-complete DV exists; it is far faster.
""",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("audit", help="exhaustive audit JSON from check_capture_alignment.py --json --exhaustive")
    p.add_argument("-o", "--output-dir", default="dropped_frames",
                   help="directory to write into (default: dropped_frames)")
    p.add_argument("--window", type=non_negative, default=4, metavar="N",
                   help="frames of context either side of the gap (default: 4)")
    p.add_argument("--reference", metavar="FILE",
                   help="a complete raw .dv covering the same capture frames, "
                        "used instead of the capture AVI. Much faster: a frame "
                        "is a byte offset rather than a sequential read")
    p.add_argument("--reference-start", type=non_negative, default=0, metavar="N",
                   help="the capture frame --reference begins at, when it is "
                        "itself a trim (default: 0)")
    p.add_argument("--no-label", action="store_true",
                   help="do not burn the frame number and status into the image")
    p.add_argument("--clips", action="store_true",
                   help="also create paired annotated MP4 clips with audio from "
                        "the complete reference and working DV")
    p.add_argument("--clip-seconds", type=positive_number, default=8.0, metavar="N",
                   help="duration of each paired clip (default: 8 seconds)")
    p.add_argument("-V", "--version", action="version",
                   version=f"render_dropped_frames.py {__version__}")
    return p.parse_args(argv)


def die(msg):
    print(f"[ERROR] {msg}", file=sys.stderr)
    raise SystemExit(1)


def usage_error(msg):
    print(f"[ERROR] {msg}", file=sys.stderr)
    print("Try 'render_dropped_frames.py --help' for more information.",
          file=sys.stderr)
    raise SystemExit(2)


def frame_to_png(raw: bytes, path: str, label: str | None,
                 fontcolor: str = "yellow"):
    """Decode one raw DV frame to a PNG, optionally with a caption."""
    cmd = ["ffmpeg", "-v", "error", "-f", "dv", "-i", "-", "-frames:v", "1"]
    if label:
        # Single quotes are escaped for the filter parser rather than
        # interpolated raw: a caption is data, not filter syntax.
        safe = label.replace("\\", "\\\\").replace("'", r"\'").replace(":", r"\:")
        # 24px keeps the caption inside a 720-wide DV frame; at 28 the tail
        # of the longest caption was clipped off the right edge.
        cmd += ["-vf", f"drawtext=text='{safe}':x=12:y=12:fontsize=24:"
                       f"fontcolor={fontcolor}:box=1:boxcolor=black@0.75"]
    cmd += ["-y", path]
    r = subprocess.run(cmd, input=raw, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    if r.returncode != 0:
        die(f"could not render {path}: {r.stderr.decode(errors='replace').strip()[:200]}")


def wanted_windows(events, window):
    """(capture_frame, event_index, absent_set) windows, merged and ordered."""
    out = []
    for i, ev in enumerate(events, 1):
        absent = sorted(ev.get("avi_frames_absent") or [])
        if not absent:
            continue
        lo, hi = absent[0] - window, absent[-1] + window
        out.append({"index": i, "dv_frame": ev.get("dv_frame"),
                    "absent": set(absent), "lo": max(0, lo), "hi": hi})
    return out


def read_from_reference(path, start, needed, frame_bytes):
    """Frames by byte offset from a complete raw DV. No sequential pass."""
    size = os.path.getsize(path)
    if size % frame_bytes:
        die(f"{path} is not a whole number of {frame_bytes}-byte frames")
    total = size // frame_bytes
    frames = {}
    with open(path, "rb") as fh:
        for n in needed:
            idx = n - start
            if idx < 0 or idx >= total:
                continue          # outside what this reference covers
            fh.seek(idx * frame_bytes)
            b = fh.read(frame_bytes)
            if len(b) == frame_bytes:
                frames[n] = b
    return frames


def read_from_capture(avi, needed, frame_bytes):
    """One sequential pass over the capture, collecting every wanted frame."""
    if not needed:
        return {}
    # The data muxer writes packets of any codec, so a capture that is not DV
    # would be cut into frame-sized pieces and rendered as garbage.
    codec = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
         "-of", "default=nw=1:nk=1", avi], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True).stdout.strip()
    if codec != "dvvideo":
        die(f"not a DV stream: {avi} (video codec '{codec or 'unknown'}', expected 'dvvideo')")
    last = max(needed)
    want = set(needed)
    frames = {}
    stderr = tempfile.TemporaryFile()
    proc = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-i", avi, "-map", "0:v:0", "-c:v", "copy", "-an",
         "-f", "data", "-"],
        stdout=subprocess.PIPE, stderr=stderr)
    n = 0
    try:
        while n <= last:
            b = proc.stdout.read(frame_bytes)
            if len(b) < frame_bytes:
                break
            if n in want:
                frames[n] = b
            n += 1
    finally:
        # The last frame anyone asked for is usually well before the end of the
        # capture, so the reader stops and closes the pipe while ffmpeg still
        # has most of the file to write. ffmpeg then dies of EPIPE and exits
        # non-zero -- our doing, not a failure. Stop it deliberately so that
        # status can be told apart from a genuine read error, which shows up
        # instead as a short read before every wanted frame was collected.
        collected_all = n > last
        if collected_all:
            proc.terminate()
        proc.stdout.close()
        proc.wait()
    stderr.seek(0)
    message = stderr.read().decode("utf-8", "replace").strip().splitlines()
    stderr.close()
    if not collected_all and proc.returncode != 0:
        die(f"ffmpeg failed reading {avi} (exit {proc.returncode}): "
            f"{message[-1] if message else 'no message'}")
    return frames


def verify_reference_alignment(reference, reference_start, dv_path, frames,
                               windows, frame_bytes):
    """Confirm --reference-start actually lines the reference up with the DV.

    A wrong --reference-start does not fail on its own: it reads a real frame
    from the wrong offset and captions it as the missing one, so the run exits
    0 and every image is confidently mislabelled. That is worse than no output,
    because it would be acted on.

    The anchor has to be independent of --reference-start, or the error cancels
    and the check passes for any value. The report supplies one: at DV frame
    `dv_frame` the DV carries the capture frame immediately AFTER the absent
    run, because that is where the absence was detected. So DV[dv_frame] and
    capture[max(absent) + 1] are the same picture. The DV side of that
    comparison is read by report index alone; only the reference side uses
    --reference-start, so a wrong value shows up as a mismatch.
    """
    if not os.path.isfile(dv_path):
        die(f"the DV this report describes is not readable: {dv_path}\n"
            "        It is needed to confirm --reference-start lines the "
            "reference up with it.\n"
            "        Without that check a wrong --reference-start renders real "
            "frames from the\n"
            "        wrong place and labels them as the missing ones. Make the "
            "DV readable, or\n"
            "        drop --reference and read the capture, where frame numbers "
            "are absolute.")
    dv_size = os.path.getsize(dv_path)
    if dv_size % frame_bytes:
        die(f"{dv_path} is not a whole number of {frame_bytes}-byte frames")
    dv_total = dv_size // frame_bytes

    # Every event, not just the first. Checking one is enough to catch a
    # --reference-start that is simply wrong, but the anchors also have to stay
    # consistent across the file: from the second event onward the report's
    # dv_frame diverges from anything derivable from --reference-start alone,
    # because each earlier drop shifts the DV by one more. A check that stopped
    # at the first match could not tell those apart.
    checked = None
    for w in windows:
        after = max(w["absent"]) + 1
        dv_frame = w["dv_frame"]
        if after not in frames or not isinstance(dv_frame, int):
            continue
        if dv_frame < 0 or dv_frame >= dv_total:
            continue
        with open(dv_path, "rb") as fh:
            fh.seek(dv_frame * frame_bytes)
            dv_raw = fh.read(frame_bytes)
        if len(dv_raw) != frame_bytes:
            continue
        if decoded_video(dv_raw) == decoded_video(frames[after]):
            if checked is None:
                checked = (after, dv_frame)
            continue
        die(f"--reference-start {reference_start} does not line "
            f"{os.path.basename(reference)} up with "
            f"{os.path.basename(dv_path)}.\n"
            f"        Capture frame {after} should be frame {dv_frame} of the "
            f"DV, but they are different pictures.\n"
            "        Rendering would label frames from the wrong place as the "
            "missing ones.\n"
            "        Check the 'trims head N' line in the matching .txt report "
            "for the right value.")
    if checked is not None:
        return checked
    die("could not verify --reference-start: no event had both its DV frame "
        "and the capture frame after the gap available")


def decoded_video(raw: bytes) -> bytes:
    """The decoded picture of one raw DV frame, for comparing two encodings."""
    r = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "dv", "-i", "-", "-map", "0:v",
         "-f", "rawvideo", "-pix_fmt", "yuv411p", "-"],
        input=raw, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        die("could not decode a DV frame: "
            + r.stderr.decode(errors="replace").strip()[:200])
    return r.stdout


def dv_clip(path, center, seconds, fps, frame_bytes):
    """Raw DV around `center`; returns bytes and the center's index in it."""
    size = os.path.getsize(path)
    if size % frame_bytes:
        die(f"{path} is not a whole number of {frame_bytes}-byte frames")
    total = size // frame_bytes
    wanted = max(1, round(seconds * fps))
    start = max(0, center - wanted // 2)
    end = min(total, start + wanted)
    if end - start < wanted:
        start = max(0, end - wanted)
    if not start <= center < end:
        die(f"clip centre frame {center} is outside {path}")
    with open(path, "rb") as fh:
        fh.seek(start * frame_bytes)
        raw = fh.read((end - start) * frame_bytes)
    if len(raw) != (end - start) * frame_bytes:
        die(f"short read while building a clip from {path}")
    return raw, center - start


def render_clip(raw, path, marker_frame, fps, text_label):
    """Encode one DV excerpt with unaltered timing/audio and a visible marker."""
    half_second = max(1, round(fps / 2))
    banner_start = max(0, marker_frame - half_second)
    banner_end = marker_frame + half_second
    safe = text_label.replace("\\", "\\\\").replace("'", r"\'").replace(":", r"\:")
    vf = (
        f"drawtext=text='{safe}':x=(w-text_w)/2:y=24:fontsize=34:"
        f"fontcolor=red:box=1:boxcolor=black@0.8:"
        f"enable='between(n\\,{banner_start}\\,{banner_end})',"
        f"drawbox=x=3:y=3:w=iw-6:h=ih-6:color=red:t=12:"
        f"enable='eq(n\\,{marker_frame})'"
    )
    temp = path + ".partial"
    cmd = [
        "ffmpeg", "-v", "error", "-f", "dv", "-i", "-",
        "-map", "0:v:0", "-map", "0:a:0?", "-vf", vf,
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
        "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k",
        "-movflags", "+faststart", "-f", "mp4", "-y", temp,
    ]
    try:
        r = subprocess.run(cmd, input=raw, stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE)
        if r.returncode != 0:
            die(f"could not render {path}: "
                + r.stderr.decode(errors="replace").strip()[:300])
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def validate_report(report, path):
    """Return exhaustive audit entries, rejecting data that could mislabel images."""
    if isinstance(report, dict):
        report = [report]
    if not isinstance(report, list) or not report:
        die(f"{path} must contain an audit object or a non-empty list of them")
    for index, entry in enumerate(report, 1):
        where = f"{path} entry {index}"
        if not isinstance(entry, dict):
            die(f"{where} is not an object")
        if entry.get("scan") != "exhaustive":
            die(f"{where} is not an exhaustive scan")
        if not isinstance(entry.get("dv"), str) or not entry["dv"]:
            die(f"{where} has no DV filename")
        frame_bytes = entry.get("frame_bytes", FRAME_BYTES_DEFAULT)
        if frame_bytes not in (120000, 144000):
            die(f"{where} has unsupported DV frame size {frame_bytes!r}")
        fps = entry.get("fps", 30000 / 1001)
        if isinstance(fps, bool) or not isinstance(fps, (int, float)) or fps <= 0:
            die(f"{where} has invalid frame rate {fps!r}")
        events = entry.get("events", [])
        if not isinstance(events, list):
            die(f"{where} has a non-list events field")
        for event_index, event in enumerate(events, 1):
            if not isinstance(event, dict):
                die(f"{where} event {event_index} is not an object")
            dv_frame = event.get("dv_frame")
            if (isinstance(dv_frame, bool) or not isinstance(dv_frame, int)
                    or dv_frame < 0):
                die(f"{where} event {event_index} has invalid DV frame {dv_frame!r}")
            absent = event.get("avi_frames_absent")
            if absent is None:
                continue
            if (not isinstance(absent, list) or not absent
                    or any(isinstance(n, bool) or not isinstance(n, int) or n < 0
                           for n in absent)):
                die(f"{where} event {event_index} has invalid absent frame numbers")
    return report


def main(argv=None):
    a = parse_args(argv)
    if a.clips and not a.reference:
        usage_error("--clips currently requires --reference")
    # Check before doing any work, so a host without ffmpeg gets one clear
    # sentence rather than a traceback after reading a capture.
    if shutil.which("ffmpeg") is None:
        die("ffmpeg is required to decode DV frames, and was not found")
    if shutil.which("ffprobe") is None:
        die("ffprobe is required to check that a capture is DV, and was not found")
    try:
        with open(a.audit, encoding="utf-8") as fh:
            report = json.load(fh)
    except Exception as e:
        die(f"could not read {a.audit}: {e}")
    report = validate_report(report, a.audit)
    actionable = [entry for entry in report if wanted_windows(entry.get("events", []), a.window)]
    if a.reference and len(actionable) > 1:
        die("--reference can only be used with one audit entry; a single raw DV "
            "cannot safely be assumed to cover several derivatives")
    if a.reference and not os.path.isfile(a.reference):
        die(f"reference not found: {a.reference}")

    total_events = 0
    for entry in report:
        events = entry.get("events") or []
        if not events:
            continue
        frame_bytes = entry.get("frame_bytes") or FRAME_BYTES_DEFAULT
        fps = entry.get("fps") or 30000 / 1001
        stem = os.path.splitext(os.path.basename(entry.get("dv", "unknown")))[0]
        windows = wanted_windows(events, a.window)
        if not windows:
            continue

        outroot = os.path.join(a.output_dir, stem)
        if os.path.exists(outroot):
            die(f"output already exists: {outroot}. Choose a new output directory "
                "or remove the old event directory first")

        render_needed = {n for w in windows for n in range(w["lo"], w["hi"] + 1)}
        # Alignment verification needs the first present capture frame after
        # every gap even when --window 0 asks to render only the absent frame.
        # Read those anchors, but keep them out of context warnings and output.
        anchor_needed = ({max(w["absent"]) + 1 for w in windows}
                         if a.reference else set())
        needed = sorted(render_needed | anchor_needed)
        if a.reference:
            src, frames = a.reference, read_from_reference(
                a.reference, a.reference_start, needed, frame_bytes)
        else:
            avi = entry.get("avi")
            if not avi or not os.path.exists(avi):
                die(f"capture not found: {avi!r}. Pass --reference instead.")
            print(f"  reading {os.path.basename(avi)} once for "
                  f"{len(windows)} event(s), {len(needed)} frame(s)...", flush=True)
            src, frames = avi, read_from_capture(avi, needed, frame_bytes)

        absent_needed = {n for w in windows for n in w["absent"]}
        unavailable_absent = sorted(absent_needed - frames.keys())
        if unavailable_absent:
            die(f"source {src} does not provide absent capture frame(s): "
                + ", ".join(map(str, unavailable_absent)))
        unavailable_context = sorted(render_needed - frames.keys())
        if unavailable_context:
            print(f"[WARN] {len(unavailable_context)} context frame(s) fall outside "
                  f"{os.path.basename(src)} and will not be rendered: "
                  + ", ".join(map(str, unavailable_context)), file=sys.stderr)

        if a.reference:
            # Absolute capture indices need no alignment check; a reference does.
            cap, idx = verify_reference_alignment(
                a.reference, a.reference_start, entry.get("dv", ""), frames,
                windows, frame_bytes)
            print(f"  alignment confirmed: capture frame {cap} is frame {idx} "
                  f"of {os.path.basename(entry['dv'])}")

        os.makedirs(outroot, exist_ok=True)
        print(f"\n{stem}: {len(windows)} dropped-frame event(s), from {os.path.basename(src)}")
        all_absent = {n for w in windows for n in w["absent"]}
        rendered = set()
        for w in windows:
            got = 0
            for n in range(w["lo"], w["hi"] + 1):
                if n not in frames or n in rendered:
                    continue
                # A nearby event's missing frame can also fall inside this
                # event's context window. Status belongs to the capture frame,
                # not the window currently being rendered, so use the union.
                missing = n in all_absent
                secs = n / fps
                tc = (f"{int(secs // 3600):02d}:{int(secs % 3600 // 60):02d}:"
                      f"{secs % 60:06.3f}")
                tag = "MISSING" if missing else "present"
                name = f"capture{n:07d}{'_MISSING' if missing else ''}.png"
                label = None if a.no_label else f"capture {n}   {tc}   {tag}"
                frame_to_png(frames[n], os.path.join(outroot, name), label,
                             "red" if missing else "yellow")
                rendered.add(n)
                got += 1
            missing_list = ", ".join(str(x) for x in sorted(w["absent"]))
            print(f"  event {w['index']:2d}  DV frame {w['dv_frame']:>7}  "
                  f"capture {missing_list} absent  ->  {got} new PNG(s) in {outroot}")
            if a.clips:
                capture_frame = min(w["absent"])
                reference_center = capture_frame - a.reference_start
                complete_raw, complete_marker = dv_clip(
                    a.reference, reference_center, a.clip_seconds, fps, frame_bytes)
                working_raw, working_marker = dv_clip(
                    entry["dv"], w["dv_frame"], a.clip_seconds, fps, frame_bytes)
                prefix = f"capture{capture_frame:07d}"
                render_clip(complete_raw, os.path.join(outroot, prefix + "_COMPLETE.mp4"),
                            complete_marker, fps, "MISSING FRAME POSITION")
                render_clip(working_raw, os.path.join(outroot, prefix + "_WORKING.mp4"),
                            working_marker, fps, "MISSING FRAME POSITION")
            total_events += 1

    if total_events == 0:
        print("No dropped-frame events in this report; nothing to render.")
    else:
        print(f"\n{total_events} event(s) rendered under {a.output_dir}/")
        print("The frame named *_MISSING.png is the one absent from the DV: it is")
        print("shown here from the capture, in the run of frames it belongs to.")
        if a.clips:
            print("Each *_COMPLETE.mp4 / *_WORKING.mp4 pair retains source audio;")
            print("the red banner marks the missing-frame position without changing timing.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
