#!/usr/bin/env python3
"""Visually audit saved alignment points using target-stable frame extraction.

This read-only diagnostic is intended after changing seek/extraction logic, when
playback no longer resembles a saved blink comparison, or before trusting old
alignment records. It tests nearby RIGHT frames against several LEFT anchors
and reports a suggested nudge plus confidence evidence. It never edits the
alignment file; uncertain or nonzero results must be reviewed visually.

Requires ffmpeg, NumPy and OpenCV (the ``cv2`` module).
"""
from __future__ import annotations

import argparse
import json
import shutil
from pathlib import Path
import subprocess
import sys

try:
    import cv2
    import numpy as np
except ImportError as error:  # pragma: no cover - depends on host packages
    cv2 = None
    np = None
    VISUAL_IMPORT_ERROR = error
else:
    VISUAL_IMPORT_ERROR = None

__version__ = "1.0.0"


def extract(path, target, count, fps, preroll, width, height):
    half = count // 2
    strip_start = max(0.0, target - half / fps)
    input_seek = max(0.0, target - preroll)
    forward = strip_start - input_seek
    if forward < -1e-9:
        raise ValueError("frame half-window exceeds target preroll")
    command = ["ffmpeg", "-v", "error", "-ss", f"{input_seek:.6f}",
               "-i", str(path), "-ss", f"{forward:.6f}",
               "-t", f"{count / fps + 1:.6f}", "-an",
               "-vf", f"scale={width}:{height},setsar=1,fps={fps}",
               "-frames:v", str(count), "-pix_fmt", "gray", "-f", "rawvideo", "-"]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        detail = result.stderr.decode("utf-8", "replace").strip()
        raise ValueError(f"ffmpeg failed: {detail or 'no diagnostic'}")
    size = width * height
    frames = len(result.stdout) // size
    if frames < count:
        raise ValueError(f"only {frames}/{count} frames extracted")
    raw = np.frombuffer(result.stdout[:count * size], dtype=np.uint8)
    return raw.reshape(count, height, width)


def gradient(frame):
    image = frame.astype(np.float32) / 255.0
    return cv2.Laplacian(cv2.GaussianBlur(image, (9, 9), 0), cv2.CV_32F)


def audit_point(left_path, right_path, secs, offset, args):
    left = [gradient(frame) for frame in extract(
        left_path, secs, args.frames, args.fps, args.preroll, args.width, args.height)]
    right = [gradient(frame) for frame in extract(
        right_path, secs - offset, args.frames, args.fps,
        args.preroll, args.width, args.height)]
    half = args.frames // 2
    margin = min(half - 2, 120)
    step = 3 if margin <= 15 else 15
    anchors = list(range(half - margin, half + margin + 1, step))
    scored = []
    choices_by_anchor = []
    for anchor in anchors:
        choices = []
        for nudge in range(-args.max_nudge, args.max_nudge + 1):
            other = anchor + nudge
            if 0 <= other < args.frames:
                _, response = cv2.phaseCorrelate(left[anchor], right[other])
                choices.append((float(response), nudge))
        choices_by_anchor.append(choices)
    for nudge in range(-args.max_nudge, args.max_nudge + 1):
        values = [score for choices in choices_by_anchor for score, candidate in choices
                  if candidate == nudge]
        if values:
            scored.append((float(np.median(values)), float(np.mean(values)), nudge))
    scored.sort(reverse=True)
    best = scored[0]
    alternatives = [row for row in scored[1:] if abs(row[2] - best[2]) > 1]
    runner = max(alternatives, default=(0.0, 0.0, 0))
    winners = [max(choices)[1] for choices in choices_by_anchor]
    agreement = winners.count(best[2]) / len(winners)
    ratio = best[0] / max(runner[0], 1e-9)
    confident = best[0] >= 0.10 and ratio >= 1.35 and agreement >= 0.55
    return {"nudge_frames": best[2],
            "suggested_offset": round(offset - best[2] / args.fps, 6),
            "median_score": round(best[0], 6),
            "runner_up_score": round(runner[0], 6),
            "confidence_ratio": round(ratio, 3),
            "anchor_agreement": round(agreement, 3),
            "confident": confident}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("alignment", type=Path,
                        help="alignment.json or directory containing compare_*/alignment.json")
    parser.add_argument("--output", type=Path, required=True, help="JSON report path")
    parser.add_argument("--revision", help="audit only points with this extraction_revision")
    parser.add_argument("--frames", type=int, default=61)
    parser.add_argument("--max-nudge", type=int, default=8)
    parser.add_argument("--fps", type=float, default=30000 / 1001)
    parser.add_argument("--preroll", type=float, default=15.0)
    parser.add_argument("--width", type=int, default=360)
    parser.add_argument("--height", type=int, default=240)
    parser.add_argument(
        "--continue-without-visual", action="store_true",
        help="explicitly write a skipped report if NumPy/OpenCV is unavailable")
    parser.add_argument("-V", "--version", action="version",
                        version=f"%(prog)s {__version__}")
    args = parser.parse_args()
    if VISUAL_IMPORT_ERROR is not None:
        message = (
            "[ERROR] Visual alignment auditing cannot run without NumPy and OpenCV.\n"
            f"        Import failed: {VISUAL_IMPORT_ERROR}\n"
            "        On Debian/Ubuntu, install them with:\n"
            "          sudo apt install python3-numpy python3-opencv"
        )
        print(message, file=sys.stderr)
        proceed = args.continue_without_visual
        if not proceed and sys.stdin.isatty():
            try:
                answer = input("Continue without the visual audit? [y/N]: ")
            except EOFError:
                answer = ""
            proceed = answer.strip().lower() in ("y", "yes")
        if not proceed:
            if not sys.stdin.isatty():
                print("        To continue non-interactively, pass "
                      "--continue-without-visual.", file=sys.stderr)
            raise SystemExit(2)
        report = {
            "read_only": True,
            "visual_audit_skipped": True,
            "reason": "NumPy/OpenCV unavailable",
            "sessions": [],
        }
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print("[WARN] Continuing without the visual audit; no alignment points "
              "were assessed.", file=sys.stderr)
        return
    if shutil.which("ffmpeg") is None:
        parser.error("ffmpeg not found")
    if args.frames < 7 or args.frames % 2 == 0:
        parser.error("--frames must be an odd integer of at least 7")
    if args.max_nudge < 2 or args.max_nudge >= args.frames // 2:
        parser.error("--max-nudge must be at least 2 and fit inside half the frame window")
    paths = ([args.alignment] if args.alignment.is_file()
             else sorted(args.alignment.glob("compare_*/alignment.json")))
    if not paths:
        parser.error(f"no alignment.json files found under {args.alignment}")
    sessions = []
    for path in paths:
        data = json.loads(path.read_text(encoding="utf-8"))
        left, right = data.get("left_file"), data.get("right_file")
        rows = []
        if not left or not right:
            rows.append({"error": "alignment lacks left_file or right_file"})
        else:
            for index, point in enumerate(data.get("offset_points") or []):
                if args.revision and point.get("extraction_revision") != args.revision:
                    continue
                row = {"index": index, "secs": point.get("secs"),
                       "saved_offset": point.get("offset")}
                try:
                    row.update(audit_point(left, right, float(point["secs"]),
                                           float(point["offset"]), args))
                except (KeyError, TypeError, ValueError) as error:
                    row["error"] = str(error)
                rows.append(row)
                print(path.parent.name, row, flush=True)
        sessions.append({"alignment": str(path), "points": rows})
    report = {"read_only": True, "fps": args.fps,
              "extraction": {"frames": args.frames, "preroll": args.preroll,
                             "width": args.width, "height": args.height},
              "sessions": sessions}
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
