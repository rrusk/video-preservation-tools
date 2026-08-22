#!/usr/bin/env python3
"""Limit extraction before an unwanted timestamp reset, with a trim guard interval."""
from dvd_staged_output import staged_output
import argparse
from fractions import Fraction
import json
import math
import os
from pathlib import Path
import shutil
import subprocess

__version__ = "1.0.0"

from dvd_audio_timing import probe, check


def prefix_limit(packets, time_base, needed):
    """Return a bounded prefix only when the first reset is beyond the trim guard."""
    if not math.isfinite(needed) or needed <= 0:
        raise ValueError('needed-through must be a positive finite number')
    times = [p['dts']*time_base for p in packets if 'dts' in p]
    if not times:
        raise ValueError('no video timestamps available')
    limit = Fraction(str(needed)) + 1
    for previous, current in zip(times, times[1:]):
        if current < previous-1:
            # Input duration is relative to its start. Leave a further half
            # second before the reset so interleaved packets cannot cross it.
            if limit + Fraction(1, 2) < previous-times[0]:
                return float(limit), float(previous-times[0])
            return None
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('input', type=Path)
    p.add_argument('--needed-through', required=True, type=float)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--report', required=True, type=Path)
    p.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    a = p.parse_args()
    required = ("ffmpeg", "ffprobe")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        p.error("required command(s) not found: " + ", ".join(missing))
    try:
        data = probe(a.input, 'v:0')
        result = prefix_limit(data['packets'], Fraction(data['streams'][0]['time_base']), a.needed_through)
        if result is None:
            print('[INFO] Extraction scope: full extraction required; no safely excluded reset.')
            return
        duration, reset = result
        print(f'[INFO] Extracting a {duration:.6f}s prefix: saved trim ends at '
              f'{a.needed_through:.6f}s, before the unwanted reset near {reset:.6f}s.', flush=True)
        with staged_output(a.output, a.report) as (candidate, candidate_report):
            subprocess.run(['ffmpeg', '-v', 'warning', '-y', '-fflags', '+genpts',
                            '-i', str(a.input), '-t', str(duration), '-map', '0:v:0',
                            '-map', '0:a?', '-map', '0:s?', '-c', 'copy',
                            '-avoid_negative_ts', 'make_zero', '-packetsize', '512',
                            '-f', 'vob', str(candidate)], check=True)
            audio = check(probe(candidate))
            video = probe(candidate, 'v:0')
            tb = Fraction(video['streams'][0]['time_base'])
            end = max((x['pts']+x.get('duration',0))*tb for x in video['packets'] if 'pts' in x)
            if end < Fraction(str(a.needed_through)) + Fraction(1, 2):
                raise ValueError('extracted prefix does not cover the saved trim with sufficient guard')
            candidate_report.write_text(json.dumps(dict(needed_through_seconds=a.needed_through,
                prefix_duration_seconds=duration, first_reset_elapsed_seconds=reset,
                trailing_reset_excluded=True, stream_copy=True, audio=audio), indent=2)+'\n')
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        p.exit(1, f'[ERROR] Extraction scope failed: {exc}\n')


if __name__ == '__main__': main()
