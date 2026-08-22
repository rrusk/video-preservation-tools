#!/usr/bin/env python3
"""Refuse chapter timestamps at or beyond the end of the media.

A chapter there can never be reached: no frame exists at or after the final
timestamp, so the entry is inert. Players accept it silently, which is what
makes the mistake expensive -- a mistyped 10:00 for 1:00 produces a file that
looks correct and carries an unreachable chapter.

Shared by the tools that write chapter metadata, so the rule and its wording
stay identical wherever chapters are applied.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys

__version__ = "1.0.0"

TIMESTAMP = re.compile(r"^CHAPTER(\d+)=(\d+):([0-5]\d):([0-5]\d(?:\.\d+)?)$")


def require_ffprobe():
    """A missing dependency must be an actionable message, not a traceback."""
    if shutil.which("ffprobe") is None:
        sys.exit("[ERROR] ffprobe not found (sudo apt install ffmpeg)")


def media_duration(video):
    """Seconds of media, or None when no usable duration can be read."""
    require_ffprobe()
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", video],
        capture_output=True, text=True)
    try:
        duration = float(probe.stdout.strip())
    except ValueError:
        return None
    return duration if duration > 0 else None


def chapters_beyond(path, duration, offset=0.0):
    """[(number, position)] for every chapter at or past the media end."""
    beyond = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            match = TIMESTAMP.match(line.strip())
            if not match:
                continue
            number, hours, minutes, seconds = match.groups()
            position = int(hours) * 3600 + int(minutes) * 60 + float(seconds) + offset
            if position >= duration:
                beyond.append((number, position))
    return beyond


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Refuse chapter timestamps at or beyond the end of the media.")
    parser.add_argument("video", help="media file the chapters will be written into")
    parser.add_argument("chapters", help="OGM chapter file to check")
    parser.add_argument(
        "--offset", type=float, default=0.0, metavar="SECONDS",
        help="seconds added to every timestamp before comparison, so a tool "
             "that shifts chapters is checked against what it will write")
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)

    duration = media_duration(args.video)
    if duration is None:
        # An unreadable duration is not a licence to write unverified chapters.
        print(f"[ERROR] could not read a usable duration for {args.video};"
              " refusing to write unverified chapters.", file=sys.stderr)
        return 2

    beyond = chapters_beyond(args.chapters, duration, args.offset)
    if not beyond:
        return 0

    shifted = f" (after the {args.offset:+.3f}s offset)" if args.offset else ""
    print(f"[ERROR] chapter(s) at or beyond the end of the media"
          f"{shifted}; duration is {duration:.3f}s:", file=sys.stderr)
    for number, position in beyond:
        print(f"        CHAPTER{number} at {position:.3f}s", file=sys.stderr)
    print("        A chapter there can never be reached. Correct the "
          "timestamps or trim the media.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
