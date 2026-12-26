#!/usr/bin/env python3
"""Check DVD audio packet continuity and preserve source audio across a video trim.

A successful decode does not establish continuous timestamps. The check reads
all audio packets, permits only time-base rounding, and fails on missing timing.
The splice operation copies one continuous source packet range, including the
last packet that starts before the picture end; it never synthesizes samples.
"""
import argparse
from fractions import Fraction
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

__version__ = "1.0.0"


def probe(path, selector='a', hashes=False):
    entries = 'stream=index,codec_name,codec_type,sample_rate,time_base,start_time:packet=stream_index,pts,dts,duration'
    args = ['ffprobe', '-v', 'error', '-select_streams', selector,
            '-show_streams', '-show_packets', '-show_entries', entries]
    if hashes:
        args += ['-show_data_hash', 'sha256']
        args[args.index(entries)] += ',data_hash'
    return json.loads(subprocess.check_output(args + ['-of', 'json', str(path)]))


def packets_for(data, stream):
    return [p for p in data['packets'] if p['stream_index'] == stream['index']]


def packet_time(packet, stream):
    return int(packet['pts']) * Fraction(stream['time_base'])


def check(data):
    summaries = []
    for stream in data['streams']:
        packets = packets_for(data, stream)
        if not packets:
            raise ValueError(f"audio stream {stream['index']} has no packets")
        tb = Fraction(stream['time_base'])
        tolerance = max(2 * tb, Fraction(1, int(stream.get('sample_rate') or 48000)))
        previous = None
        previous_dts = None
        largest = Fraction(0)
        issues = []
        total = Fraction(0)
        for i, packet in enumerate(packets):
            if 'pts' not in packet or int(packet.get('duration', 0)) <= 0:
                raise ValueError(f"audio stream {stream['index']} packet {i} has missing PTS/duration")
            pts = packet_time(packet, stream)
            duration = int(packet['duration']) * tb
            if 'dts' in packet:
                dts = int(packet['dts'])
                if previous_dts is not None and dts <= previous_dts:
                    raise ValueError(f"audio stream {stream['index']} has non-increasing DTS at packet {i}")
                previous_dts = dts
            samples = {'ac3': 1536, 'mp2': 1152}.get(stream['codec_name'])
            if samples and stream.get('sample_rate'):
                nominal = Fraction(samples, int(stream['sample_rate']))
                if abs(duration - nominal) > tolerance:
                    raise ValueError(f"audio stream {stream['index']} packet {i} duration differs from its codec frame")
            if previous is not None:
                delta = pts - previous
                largest = max(largest, abs(delta))
                if abs(delta) > tolerance:
                    if len(issues) < 5:
                        issues.append(f"packet {i} at {float(pts):.6f}s: {float(delta):+.6f}s gap/overlap")
            previous = pts + duration
            total += duration
        if issues:
            raise ValueError(f"audio stream {stream['index']} is not continuous: " + '; '.join(issues))
        first = packet_time(packets[0], stream)
        # Also catch accumulated small timestamp errors that pass local rounding.
        if abs(previous - first - total) > tolerance:
            raise ValueError(f"audio stream {stream['index']} accumulates timestamp drift")
        summaries.append(dict(index=stream['index'], codec=stream['codec_name'],
                              packets=len(packets), start_seconds=float(first),
                              end_seconds=float(previous), duration_seconds=float(total),
                              max_step_error_seconds=float(largest)))
    return summaries


def video_start(path):
    data = json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', 'v:0',
        '-show_entries', 'stream=start_time', '-of', 'json', str(path)]))
    return Fraction(data['streams'][0]['start_time'])


def video_end(path, packets, stream):
    # Decode only the last GOPs: container duration and a missing final packet
    # PTS do not establish where the final displayed picture ends.
    tb = Fraction(stream['time_base'])
    latest = max(int(p['pts']) * tb for p in packets if 'pts' in p)
    seek = max(Fraction(0), latest - 3)
    # The interval is closed past the last packet: ffprobe reads nothing for
    # one left open.
    data = json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-read_intervals', f'{float(seek):.6f}%{float(latest + 1):.6f}',
        '-select_streams', 'v:0', '-show_frames', '-show_entries',
        'frame=best_effort_timestamp_time,duration_time', '-of', 'json', str(path)]))
    ends = [Fraction(f['best_effort_timestamp_time']) + Fraction(f['duration_time'])
            for f in data['frames'] if 'best_effort_timestamp_time' in f and 'duration_time' in f]
    if not ends or max(ends) < latest:
        raise ValueError('could not establish the final decoded picture boundary')
    return max(ends)


def ffmpeg(args, log):
    with log.open('wb') as out:
        result = subprocess.run(['ffmpeg', '-hide_banner', '-v', 'warning', '-nostdin'] + args,
                                stdout=out, stderr=subprocess.STDOUT)
    if result.returncode:
        print(log.read_text(errors='replace')[-4000:], file=sys.stderr)
        raise ValueError(f"ffmpeg failed; see {log}")


def restore(args):
    # The first front packet fixes the outward-rounded audio start. The end
    # belongs to the picture clock and is exclusive. Verify the selected bytes
    # independently of FFmpeg's seeking and timestamp rebasing.
    source = probe(args.source, 'a:0', True)
    check(source)
    front = probe(args.front, 'a:0', True)
    check(front)
    if len(source['streams']) != 1 or len(front['streams']) != 1:
        raise ValueError('splice requires one selected source/front audio stream')
    ss, fs = source['streams'][0], front['streams'][0]
    first = front['packets'][0]
    start = packet_time(first, fs)
    requested_end = Fraction(args.end)
    source_video_start = video_start(args.front)
    target_video_start = video_start(args.video)
    before_video = probe(args.video, 'v:0', True)
    picture_end = video_end(args.video, before_video['packets'], before_video['streams'][0])
    end = min(requested_end, source_video_start + picture_end - target_video_start)
    expected = [p for p in source['packets'] if start - Fraction(1, 90000) <= packet_time(p, ss) < end]
    if not expected or expected[0]['data_hash'] != first['data_hash']:
        raise ValueError('front audio does not begin at the expected source packet')
    expected_hashes = [p['data_hash'] for p in expected]
    output = Path(args.output)
    if output.exists():
        raise ValueError(f'output already exists: {output}')
    target_audio_start = target_video_start + start - source_video_start
    # Read sequentially and cut compressed packets. Input seeking is avoided;
    # one tick of outward rounding prevents a rounded decimal excluding packet 0.
    with tempfile.TemporaryDirectory(prefix='dvd-audio-', dir=output.parent) as tmp:
        audio = Path(tmp) / 'audio.nut'
        ffmpeg(['-copyts', '-i', args.source, '-ss', f'{float(start - Fraction(1, 90000)):.9f}',
                '-to', f'{float(end):.9f}', '-map', '0:a:0', '-c', 'copy', '-f', 'nut', str(audio)],
               output.with_suffix('.audio-cut.log'))
        cut = probe(audio, 'a:0', True)
        check(cut)
        if [p['data_hash'] for p in cut['packets']] != expected_hashes:
            raise ValueError('audio packet selection differs from the source range')
        cut_start = packet_time(cut['packets'][0], cut['streams'][0])
        offset = target_audio_start - cut_start
        try:
            ffmpeg(['-copyts', '-i', args.video, '-itsoffset', f'{float(offset):.9f}',
                    '-i', str(audio), '-map', '0:v:0', '-map', '1:a:0', '-c', 'copy',
                    '-packetsize', '512', '-f', 'vob', str(output)], output.with_suffix('.mux.log'))
            actual = probe(output, 'a:0', True)
            summary = check(actual)
            if [p['data_hash'] for p in actual['packets']] != expected_hashes:
                raise ValueError('mux changed the selected audio packet sequence')
            actual_offset = packet_time(actual['packets'][0], actual['streams'][0]) - video_start(output)
            wanted_offset = start - source_video_start
            if abs(actual_offset - wanted_offset) > Fraction(2, 90000):
                raise ValueError('mux changed the source audio/video start offset')
            before = before_video['packets']
            after = probe(output, 'v:0', True)['packets']
            if [p['data_hash'] for p in before] != [p['data_hash'] for p in after]:
                raise ValueError('audio replacement changed video packets')
        except BaseException:
            output.unlink(missing_ok=True)
            raise
    return dict(audio=summary, source_audio_start_seconds=float(start),
                source_end_exclusive_seconds=float(end),
                requested_end_exclusive_seconds=float(requested_end),
                output_picture_end_seconds=float(picture_end),
                source_audio_video_offset_seconds=float(wanted_offset),
                output_audio_video_offset_seconds=float(actual_offset),
                audio_packets_identical_to_source=True, video_packets_unchanged=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    audit = sub.add_parser('check', help='reject audio timestamp gaps, overlaps, or missing timing')
    audit.add_argument('input')
    audit.add_argument('--report')
    splice = sub.add_parser('restore', help='copy continuous source audio over a verified video splice')
    for name in ['source', 'front', 'video', 'end', 'output', 'report']:
        splice.add_argument('--' + name, required=True)
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    required = ("ffmpeg", "ffprobe")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        parser.error("required command(s) not found: " + ", ".join(missing))
    try:
        result = dict(audio=check(probe(args.input))) if args.command == 'check' else restore(args)
        if args.report:
            Path(args.report).write_text(json.dumps(result, indent=2) + '\n')
        print('[INFO] Audio timing verified: ' + ', '.join(
            f"{s['codec']} stream {s['index']}: {s['packets']} continuous packets" for s in result['audio']))
        if not result['audio']:
            print('[INFO] No audio streams present.')
        return 0
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        print(f'[ERROR] Audio timing verification failed: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
