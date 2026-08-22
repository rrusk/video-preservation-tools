#!/usr/bin/env python3
"""Explicit approximate trim fallback; never creates a verified trim receipt."""
import argparse
import json
import math
import os
from pathlib import Path
import shutil
import subprocess

__version__ = "1.0.0"


def seconds(value):
    try:
        parts = value.split(':')
        if not 1 <= len(parts) <= 3:
            raise ValueError()
        result = 0.0
        for part in parts:
            component = float(part)
            if component < 0 or not math.isfinite(component):
                raise ValueError()
            result = result * 60 + component
        return result
    except ValueError:
        raise argparse.ArgumentTypeError('Expected nonnegative seconds or HH:MM:SS')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--start', type=seconds, default=0.0)
    parser.add_argument('--end', default='')
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    required = ("ffmpeg",)
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        parser.error("required command(s) not found: " + ", ".join(missing))
    try:
        end = seconds(args.end) if args.end else None
    except argparse.ArgumentTypeError as exc:
        parser.error(str(exc))
    if end is not None and end <= args.start:
        parser.error('--end must be greater than --start')
    if not args.source.is_file():
        parser.error('Source file does not exist')
    output = args.source.with_name(args.source.stem + '_trimmed_unverified.mpg')
    annotations = output.with_suffix('.annotations')
    if output.exists() or annotations.exists():
        parser.error(f'Refusing to overwrite existing output or annotations: {output}')
    annotations.mkdir()
    command = ['ffmpeg', '-nostdin', '-n', '-v', 'warning', '-fflags', '+genpts',
               '-i', str(args.source.resolve()), '-ss', str(args.start)]
    if end is not None:
        command += ['-t', str(end - args.start)]
    command += ['-map', '0:v:0', '-map', '0:a?', '-map', '0:s?', '-c', 'copy',
                '-avoid_negative_ts', 'make_zero', '-f', 'vob', str(output.resolve())]
    print('[WARN] Best-effort cut: times are relative to playback start, cuts are approximate; '
          'audio sync, completeness and clean decoding are not guaranteed.', flush=True)
    with (annotations / 'trim.log').open('w') as log:
        result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT)
    nonempty = output.exists() and output.stat().st_size > 0
    decode_rc = None
    if nonempty:
        with (annotations / 'decode.log').open('w') as log:
            decode_rc = subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-i',
                str(output.resolve()), '-map', '0:v:0', '-map', '0:a?', '-f', 'null', '-'],
                stdout=log, stderr=subprocess.STDOUT).returncode
    failed = not nonempty or result.returncode != 0 or decode_rc != 0
    report = {'status': 'failed' if failed else 'unverified',
              'override': '--allow-anomalies', 'source': str(args.source.resolve()),
              'requested_start_playback_seconds': args.start,
              'requested_end_playback_seconds': end, 'boundaries_verified': False,
              'ffmpeg_returncode': result.returncode, 'decode_returncode': decode_rc,
              'command': command, 'warning': 'May contain corruption, timing errors or incomplete content. Review trim.log and decode.log and watch/listen to the output.'}
    (annotations / 'anomaly_override.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'[WARN] {"UNVERIFIED output retained" if nonempty else "No usable output produced"}: {output}')
    print(f'Logs and warning report: {annotations}')
    if failed:
        print('[ERROR] Processing or decode failed; any retained file is partial/unverified. See logs.')
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())
