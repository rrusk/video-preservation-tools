#!/usr/bin/env python3
"""Compare decoded sound placement with a reference, in seekable windows.

Positive placement means the copy sounds later on its timeline. Without a
picture-content match this is not a lip-sync verdict: a video trim/duplicate
can move the matching picture too. Native decoded-frame timestamps, not a
continuous sample clock, place the correlated samples.
"""
from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))

__version__ = "1.0.0"


def seconds(value):
    try:
        parts = value.split(":")
        if len(parts) > 3:
            raise ValueError
        number = 0.
        for part in parts:
            number = number * 60 + float(part)
        if number < 0 or not math.isfinite(number):
            raise ValueError
        return number
    except ValueError:
        raise argparse.ArgumentTypeError("expected nonnegative seconds, MM:SS, or HH:MM:SS.mmm")


def finite_float(value):
    try:
        number = float(value)
        if not math.isfinite(number):
            raise ValueError
        return number
    except ValueError:
        raise argparse.ArgumentTypeError("expected a finite number")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("copy", type=Path)
    parser.add_argument("--start", type=seconds, action="append",
                        help="source/copy timeline position; repeat for several windows")
    parser.add_argument("--duration", type=seconds, default=20.)
    parser.add_argument("--search-seconds", type=finite_float, default=2.)
    parser.add_argument("--expected-audio-shift", type=finite_float, default=0.,
                        help="documented intentional audio delay in seconds, subtracted only in the residual")
    parser.add_argument("--sample-count-control", type=Path,
                        help="AAC/MP4 made from the same source: establish its sample-zero alignment, "
                             "then compare absolute decoded sample numbers, independently of timestamp shifts")
    parser.add_argument("--picture", action="store_true",
                        help="also match distinguishable decoded pictures near each audio window's centre")
    parser.add_argument("--picture-duration", type=seconds, default=4.,
                        help="picture-matching window in seconds (default: 4)")
    parser.add_argument("--picture-search-seconds", type=finite_float, default=.25,
                        help="search range for matching pictures on either side (default: .25)")
    parser.add_argument("--output", type=Path, help="write JSON exclusively to a new file")
    parser.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    args = parser.parse_args(argv)
    if args.duration <= 0 or args.search_seconds <= 0 or args.duration <= 2*args.search_seconds:
        parser.error("duration must exceed twice the positive search-seconds")
    if args.picture_duration <= 0 or args.picture_search_seconds <= 0:
        parser.error("picture duration and search range must be positive")
    if args.output and args.output.exists():
        parser.error(f"output already exists: {args.output}")
    starts = args.start or [0.]
    try:
        from audio_sync import (audio_stream, correlate, decode_window, measure, probe,
                                decode_pictures, picture_match, interlaced_picture)
        required = ("ffmpeg", "ffprobe")
        missing = [name for name in required if shutil.which(name) is None]
        if missing:
            raise ValueError(f"required tool(s) not found: {', '.join(missing)}")
        info = [probe(args.reference), probe(args.copy)]
        control_info = probe(args.sample_count_control) if args.sample_count_control else None
        reference_interlaced = interlaced_picture(args.reference) if args.picture else False
        copy_interlaced = interlaced_picture(args.copy) if args.picture else False
        heads = None
        if control_info:
            rate = int(audio_stream(info[0])["sample_rate"])
            heads = {}
            for duration in (20, 60):
                source_head = decode_window(args.reference, 0, duration, info[0])
                for key, path, meta in (("copy", args.copy, info[1]),
                                        ("control", args.sample_count_control, control_info)):
                    other = decode_window(path, 0, duration, meta)
                    heads[key] = correlate(source_head.audio[:duration*rate],
                                           other.audio[:duration*rate], 2*rate)
                if all(h["conclusive"] for h in heads.values()):
                    break
        rows = []
        for start in starts:
            reference = decode_window(args.reference, start, args.duration, info[0])
            candidate = decode_window(args.copy, start, args.duration, info[1])
            # Copy and control are measured from one effective start, so their
            # sample numbers are read at the same reference sample.
            control = (decode_window(args.sample_count_control, start, args.duration, control_info)
                       if control_info else None)
            shared = (control,) if control is not None else ()
            row = measure(reference, candidate, start, args.duration, args.search_seconds, shared)
            rate = row["sample_rate"]
            row["residual_samples_median"] = row["placement_samples_median"] - args.expected_audio_shift*rate
            row["placement_ms_median"] = row["placement_samples_median"] * 1000 / rate
            if control is not None:
                row["control"] = measure(reference, control, start, args.duration, args.search_seconds,
                                         (candidate,))
                if row["source_anchor_local_sample"] != row["control"]["source_anchor_local_sample"]:
                    raise ValueError("copy and control were measured at different source samples")
                left = row["copy_sample_number_at_source_anchor"]
                right = row["control"]["copy_sample_number_at_source_anchor"]
                if left is None or right is None:
                    raise ValueError("sample-count comparison requires two supported AAC-LC/MP4 files")
                row["ordered_difference_vs_control_samples"] = left-right
            if args.picture:
                picture_start = max(0., start+(args.duration-args.picture_duration)/2)
                source_pictures = decode_pictures(args.reference, picture_start, args.picture_duration,
                                                  reference_interlaced)
                copy_pictures = decode_pictures(args.copy, picture_start, args.picture_duration, copy_interlaced)
                match = picture_match(source_pictures, copy_pictures, args.picture_search_seconds)
                row["picture"] = match
                if match["conclusive"]:
                    row["added_av_error_ms"] = row["placement_ms_median"]-match["shift_seconds_median"]*1000
                    row["picture_match_spread_ms"] = (match["shift_seconds_max"]-match["shift_seconds_min"])*1000
            rows.append(row)
        report = {"tool": f"measure_av_sync.py {__version__}", "reference": str(args.reference),
                  "copy": str(args.copy), "expected_audio_shift_seconds": args.expected_audio_shift,
                  "sign": "positive means copy audio later than reference audio",
                  "picture_content_verified": bool(args.picture and all(r["picture"]["conclusive"] for r in rows)),
                  "windows": rows}
        if control_info:
            report["sample_count_control"] = str(args.sample_count_control)
            report["ordered_head_checks"] = heads
            offsets = [r["ordered_difference_vs_control_samples"] for r in rows]
            clear = (all(r["conclusive"] and r["control"]["conclusive"] for r in rows)
                     and all(h["conclusive"] for h in heads.values())
                     and heads["control"]["lag_samples"] == 0)
            agrees = clear and len(set(offsets+[heads["copy"]["lag_samples"]])) == 1
            report["priming_verdict"] = ("1024-sample delay" if agrees and offsets[0] == 1024 else
                                        "aligned samples" if agrees and offsets[0] == 0 else "needs review")
            report["control_limit"] = "Control timestamps are not the reference. DV sound is matched directly " \
                                      "at every window; the control supplies sample ordinals. " \
                                      "Unobserved changes between windows remain untested."
        body = json.dumps(report, indent=2, allow_nan=False) + "\n"
        if args.output:
            with args.output.open("x") as output:
                output.write(body)
        else:
            print(body, end="")
        return 0 if all(r["conclusive"] and (not args.picture or r["picture"]["conclusive"]) for r in rows) else 1
    except (OSError, RuntimeError, ValueError, KeyError, ImportError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("[ERROR] Interrupted; no media changed.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
