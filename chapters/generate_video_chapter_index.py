#!/usr/bin/env python3
"""Generate a compact human-readable index for finished chaptered videos."""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
from pathlib import Path

__version__ = "1.0.0"
MEDIA_SUFFIXES = {".mp4", ".mkv", ".mov", ".m4v"}


def fail(message: str) -> None:
    raise SystemExit(f"[ERROR] {message}")


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Write a compact duration and chapter index for the standalone "
            "viewing videos in a directory. Files with zero or one chapter "
            "show only their duration; multi-chapter files list every mark."
        )
    )
    parser.add_argument("directory", type=Path, help="directory of viewing videos")
    parser.add_argument(
        "-o", "--output", type=Path,
        help="output text file (default: DIRECTORY/VIDEO_CHAPTERS.txt)",
    )
    parser.add_argument(
        "--recursive", action="store_true",
        help="include videos below subdirectories and print relative paths",
    )
    parser.add_argument(
        "-V", "--version", action="version", version=f"%(prog)s {__version__}"
    )
    return parser.parse_args()


def timestamp(seconds: float, milliseconds: bool = False) -> str:
    if milliseconds:
        total = round(seconds * 1000)
        hours, remainder = divmod(total, 3_600_000)
        minutes, remainder = divmod(remainder, 60_000)
        secs, millis = divmod(remainder, 1000)
        return f"{hours}:{minutes:02d}:{secs:02d}.{millis:03d}"
    total = round(seconds)
    hours, remainder = divmod(total, 3600)
    minutes, secs = divmod(remainder, 60)
    return f"{hours}:{minutes:02d}:{secs:02d}"


def probe(path: Path) -> dict:
    result = subprocess.run(
        [
            "ffprobe", "-v", "error", "-show_format", "-show_chapters",
            "-of", "json", str(path),
        ],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode:
        fail(f"ffprobe could not read {path}: {result.stderr.strip()}")
    try:
        data = json.loads(result.stdout)
        float(data["format"]["duration"])
    except (KeyError, TypeError, ValueError, json.JSONDecodeError) as error:
        fail(f"ffprobe returned incomplete metadata for {path}: {error}")
    return data


def is_chapter_recovery_artifact(path) -> bool:
    """True for the sidecar artifacts of a pending daily_chapters.sh edit."""
    return ".daily-chapters-recovery." in path.name


def main() -> None:
    args = arguments()
    if not args.directory.is_dir():
        fail(f"directory not found: {args.directory}")
    if not shutil.which("ffprobe"):
        fail("ffprobe not found; install FFmpeg")
    output = args.output or args.directory / "VIDEO_CHAPTERS.txt"
    iterator = args.directory.rglob("*") if args.recursive else args.directory.iterdir()
    # is_file() follows symlinks, so the *.daily-chapters-recovery.* symlink
    # daily_chapters.sh leaves beside a video during a pending chapter edit
    # would otherwise list that video a second time under another name.
    videos = sorted(
        path for path in iterator
        if path.is_file() and path.suffix.lower() in MEDIA_SUFFIXES
        and not is_chapter_recovery_artifact(path)
    )
    if not videos:
        fail(f"no supported viewing videos found in {args.directory}")

    lines = [
        "VIDEO AND CHAPTER INDEX",
        "=======================",
        "",
        "These are the primary viewing copies in this directory.",
        "Additional versions and archival originals may be stored separately.",
        "",
    ]
    for video in videos:
        data = probe(video)
        label = str(video.relative_to(args.directory))
        chapters = data.get("chapters", [])
        lines.extend((label, f"  Duration: {timestamp(float(data['format']['duration']))}"))
        if len(chapters) > 1:
            for number, chapter in enumerate(chapters, 1):
                try:
                    start = float(chapter["start_time"])
                except (KeyError, TypeError, ValueError):
                    fail(f"chapter {number} in {video} has no valid start time")
                title = (chapter.get("tags") or {}).get("title") or f"Chapter {number}"
                lines.append(f"  {number:2d}. {timestamp(start, True)}  {title}")
        lines.append("")

    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_name(f".{output.name}.tmp")
    temporary.write_text("\n".join(lines), encoding="utf-8")
    temporary.replace(output)
    print(f"Wrote {output} ({len(videos)} video(s))")


if __name__ == "__main__":
    main()
