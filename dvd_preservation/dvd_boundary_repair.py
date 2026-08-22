#!/usr/bin/env python3
"""Repair the verified single-reset AC-3 / duplicate-picture DVD boundary pattern.

Other patterns are refused. Video payloads are copied; the duplicate-timestamp
picture receives its own frame interval. Audio is decoded, padded at the reset,
and re-encoded to AC-3 to preserve the stable A/V relation on either side.
"""
from dvd_staged_output import staged_output
import argparse
from fractions import Fraction
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import wave

__version__ = "1.0.0"

from dvd_audio_timing import probe, check


def plan(source, baseline):
    original_a, repaired_a = probe(source), probe(baseline)
    if len(original_a['streams']) != 1 or len(repaired_a['streams']) != 1:
        raise ValueError('boundary repair requires exactly one audio stream')
    stream = original_a['streams'][0]
    if stream['codec_name'] != 'ac3' or int(stream['sample_rate']) != 48000:
        raise ValueError('boundary repair supports 48 kHz AC-3 only')
    a, b = original_a['packets'], repaired_a['packets']
    if len(a) != len(b):
        raise ValueError('ordinary remux changed the audio packet count')
    tb = Fraction(stream['time_base'])
    bt = Fraction(repaired_a['streams'][0]['time_base'])
    step = Fraction(1536, 48000)
    resets = [i for i in range(1, len(a)) if a[i]['pts'] < a[i-1]['pts']]
    if len(resets) != 1:
        raise ValueError('requires exactly one source audio reset')
    ai = resets[0]
    if not 4 <= ai < len(a)-4:
        raise ValueError('reset too close to an endpoint')
    for i in range(1, len(a)):
        if i != ai and abs((a[i]['pts']-a[i-1]['pts'])*tb-step) > 2*tb:
            raise ValueError('additional source audio discontinuity')
    for left, right in ((0, ai-1), (ai+1, len(b))):
        for i in range(left+1, right):
            if abs((b[i]['pts']-b[left]['pts'])*bt-(i-left)*step) > 2*bt:
                raise ValueError('remux audio does not have stable boundary-local damage')
    va, vb = probe(source, 'v:0', True), probe(baseline, 'v:0', True)
    x, y = va['packets'], vb['packets']
    if [p['data_hash'] for p in x] != [p['data_hash'] for p in y]:
        raise ValueError('ordinary remux changed video payloads')
    if va['streams'][0]['codec_name'] != 'mpeg2video':
        raise ValueError('requires MPEG-2 video')
    vtb = Fraction(vb['streams'][0]['time_base'])
    duplicates = [i for i in range(1, len(y)) if 'pts' in y[i] and
                  'pts' in y[i-1] and y[i]['pts'] == y[i-1]['pts']]
    vr = [i for i in range(1, len(x)) if 'dts' in x[i] and 'dts' in x[i-1]
          and x[i]['dts'] < x[i-1]['dts']]
    if len(duplicates) != 1 or vr != [duplicates[0]-1]:
        raise ValueError('requires one adjacent duplicate picture at the source video reset')
    vi = duplicates[0]
    ticks = y[vi]['duration']
    frame = ticks * vtb
    if frame != Fraction(1001, 30000):
        raise ValueError('requires the tested NTSC frame interval')
    if abs(y[vi]['pts']*vtb-b[ai+1]['pts']*bt) > 1:
        raise ValueError('audio and video reset locations do not agree')
    gap = (b[ai+1]['pts']-b[0]['pts'])*bt-(ai+1)*step+frame
    if not 0 < gap < Fraction(1, 2):
        raise ValueError('required silence is outside the supported sub-second range')
    samples = int(gap*48000 + Fraction(1, 2))
    return dict(audio_packet=ai, video_packet=vi, video_shift_ticks=ticks,
                video_shift_seconds=float(frame), silence_samples=samples,
                audio_start_seconds=float(b[0]['pts']*bt),
                source_audio_samples=len(a)*1536, video_packets=len(x),
                audio_reencoded=True), y


def command(args, log):
    with open(log, 'w') as handle:
        subprocess.run(args, stdout=handle, stderr=subprocess.STDOUT, check=True)


def _repair(source, baseline, output, report):
    recipe, before = plan(source, baseline)
    if probe(baseline, 's')['packets']:
        raise ValueError('boundary fallback cannot preserve subtitle packets')
    metadata = json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_entries',
        'stream=bit_rate', '-of', 'json', str(source)]))
    bitrate = int(metadata['streams'][0]['bit_rate'])
    if not 32000 <= bitrate <= 640000:
        raise ValueError('unsupported AC-3 bitrate')
    recipe['audio_bitrate'] = bitrate
    print('[WARN] DVD boundary repair: preserving every video packet; shifting later '
          f'pictures by {recipe["video_shift_seconds"]:.6f}s and inserting '
          f'{recipe["silence_samples"]} silence samples. AC-3 audio will be re-encoded.', flush=True)
    with tempfile.TemporaryDirectory(prefix='.dvd_boundary_', dir=output.parent) as tmp:
        work = Path(tmp)
        decoded, padded = work/'decoded.wav', work/'padded.wav'
        command(['ffmpeg', '-v', 'error', '-y', '-i', str(source), '-map', '0:a:0',
                 '-c:a', 'pcm_s16le', str(decoded)], work/'decode.log')
        if (work/'decode.log').stat().st_size:
            raise ValueError('source audio decode reported errors')
        with wave.open(str(decoded), 'rb') as src, wave.open(str(padded), 'wb') as dst:
            if src.getnframes() != recipe['source_audio_samples']:
                raise ValueError('decoded sample count differs from source packets')
            dst.setparams(src.getparams())
            left = recipe['audio_packet']*1536
            while left:
                count = min(left, 480000)
                dst.writeframesraw(src.readframes(count)); left -= count
            dst.writeframesraw(bytes(recipe['silence_samples']*src.getnchannels()*src.getsampwidth()))
            while True:
                block = src.readframes(480000)
                if not block:
                    break
                dst.writeframesraw(block)
        # Avoid commas: older FFmpeg bitstream-filter parsing splits expressions
        # at commas even inside quotes. ceil maps N before/after the join to 0/1.
        vi = recipe['video_packet']-1
        shift = f'ceil((N-{vi})/(abs(N-{vi})+1))*{recipe["video_shift_ticks"]}'
        command(['ffmpeg', '-v', 'warning', '-y', '-copyts', '-fflags', '+genpts',
                 '-i', str(baseline), '-itsoffset', str(recipe['audio_start_seconds']),
                 '-i', str(padded), '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'copy',
                 '-bsf:v', f'setts=pts=PTS+{shift}:dts=DTS+{shift}',
                 '-c:a', 'ac3', '-b:a', str(bitrate), '-packetsize', '512', '-f', 'vob',
                 str(output)], work/'encode.log')
        log = (work/'encode.log').read_text()
        if any(s in log.lower() for s in ('non-monoton', 'invalid dts', 'timestamps are unset')):
            raise ValueError('boundary remux still reports timestamp defects')
        after = probe(output, 'v:0', True)['packets']
        if [p['data_hash'] for p in before] != [p['data_hash'] for p in after]:
            raise ValueError('boundary repair changed video payloads')
        for i, (a, b) in enumerate(zip(before, after)):
            if 'pts' in a and 'pts' in b:
                expected = recipe['video_shift_ticks'] if i >= recipe['video_packet'] else 0
                if b['pts']-a['pts'] != expected:
                    raise ValueError('unexpected video timestamp shift')
        recipe['audio'] = check(probe(output))
        audio = recipe['audio'][0]
        expected_samples = recipe['source_audio_samples'] + recipe['silence_samples'] + 256
        if not expected_samples <= audio['packets']*1536 < expected_samples+1536:
            raise ValueError('re-encoded audio has unexpected sample loss or padding')
        expected_start = recipe['audio_start_seconds'] - 256/48000
        if abs(audio['start_seconds']-expected_start) > 2/90000:
            raise ValueError('AC-3 encoder delay was not compensated by timestamps')
        command(['ffmpeg', '-v', 'error', '-i', str(output), '-map', '0:v:0',
                 '-map', '0:a:0', '-f', 'null', '-'], work/'verify.log')
        if (work/'verify.log').stat().st_size:
            raise ValueError('repaired video/audio failed clean full decode')
        recipe.update(video_packets_unchanged=True, full_decode_verified=True)
        report.write_text(json.dumps(recipe, indent=2)+'\n')


def repair(source, baseline, output, report):
    with staged_output(output, report) as (candidate, candidate_report):
        return _repair(source, baseline, candidate, candidate_report)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('source', type=Path)
    p.add_argument('baseline', type=Path)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--report', type=Path, required=True)
    p.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    a = p.parse_args()
    required = ("ffmpeg", "ffprobe")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        p.error("required command(s) not found: " + ", ".join(missing))
    try:
        repair(a.source, a.baseline, a.output, a.report)
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        p.exit(1, f'[ERROR] Boundary repair refused: {exc}\n')


if __name__ == '__main__':
    main()
