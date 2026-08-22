#!/usr/bin/env python3
"""Apply reviewed one-bit MPEG-2 repairs, guarded by complete packet SHA256 hashes.

A repair is applied only to a disc listed by name in dvd_video_bit_repairs.json
beside this script, or in dvd_video_bit_repairs_wrapper.json there (a local
list, never published), and only where the packet's whole hash matches. Each
listed fix is one reviewed against another transfer of the same footage. No
generic bit guessing or error concealment is performed.
"""
from dvd_staged_output import staged_output
import argparse
import json
import mmap
import os
from pathlib import Path
import shutil
import subprocess

__version__ = "1.0.0"

def video_packets(path):
    return json.loads(subprocess.check_output([
        'ffprobe','-v','error','-select_streams','v:0','-show_packets',
        '-show_entries','packet=pts,dts,pos,data_hash','-show_data_hash','sha256',
        '-of','json',str(path)]))['packets']


CATALOGS = [Path(__file__).with_name(name) for name in
            ('dvd_video_bit_repairs.json', 'dvd_video_bit_repairs_wrapper.json')]


def catalog():
    """Every listed repair: the published list, then the local one if present."""
    return [recipe for path in CATALOGS if path.is_file()
            for recipe in json.loads(path.read_text())]


def locate_bit(path, recipe, start_at=0, stop_at=None):
    """Find context in video PES payload, including across PES header boundaries."""
    context = bytes.fromhex(recipe['context_hex'])
    matches = []
    tail, offsets = b'', []
    with path.open('rb') as handle, mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as data:
        cursor = max(0, start_at)
        stop = len(data) if stop_at is None else min(len(data), stop_at)
        while True:
            pos = data.find(b'\x00\x00\x01', cursor, stop)
            if pos < 0:
                break
            code = data[pos+3]
            if code == 0xba:
                cursor = pos+14+(data[pos+13]&7)
                continue
            if code == 0xb9:
                cursor = pos+4
                continue
            if code < 0xbb:
                cursor = pos+4
                continue
            length = int.from_bytes(data[pos+4:pos+6], 'big')
            end = pos+6+length
            if code != 0xe0:
                cursor = end
                continue
            if not length or end > len(data) or data[pos+6] & 0xc0 != 0x80:
                raise ValueError('unsupported or malformed MPEG-2 video PES header')
            start = pos+9+data[pos+8]
            if start > end:
                raise ValueError('invalid PES header length')
            payload = data[start:end]
            joined = tail+payload
            begin = 0
            while True:
                hit = joined.find(context, begin)
                if hit < 0:
                    break
                byte = hit+recipe['context_offset']
                matches.append(offsets[byte] if byte < len(tail) else start+byte-len(tail))
                begin = hit+1
            keep = min(len(context)-1, len(joined))
            # PES packets here are larger than the context, but handle short
            # payloads too without losing the physical mapping across headers.
            locations = (list(range(end-keep,end)) if len(payload)>=keep else
                         (offsets+list(range(start,end)))[-keep:])
            tail, offsets = joined[-keep:], locations
            cursor = end
    if len(matches) != 1:
        raise ValueError(f'expected one video-payload context match, found {len(matches)}')
    return matches[0]


def _repair(source, output, report, stem):
    recipe = next((x for x in catalog() if x['stem']==stem), None)
    if recipe is None:
        return False
    before = video_packets(source)
    hashes = [p['data_hash'].removeprefix('SHA256:') for p in before]
    if recipe['packet_sha256'] not in hashes:
        if recipe['fixed_packet_sha256'] in hashes:
            print('[INFO] Known MPEG-2 bit repair is already present.')
            return False
        raise ValueError('known-disc video packet differs from the reviewed repair; refusing to guess')
    if hashes.count(recipe['packet_sha256']) != 1:
        raise ValueError('damaged video packet is not unique')
    packet = hashes.index(recipe['packet_sha256'])
    if 'pos' not in before[packet]:
        raise ValueError('reviewed video packet has no physical position')
    packet_start = int(before[packet]['pos'])
    position = locate_bit(source, recipe, max(0, packet_start-32), packet_start+131072)
    shutil.copy2(source, output)
    with output.open('r+b') as handle:
        handle.seek(position)
        if handle.read(1) != bytes([recipe['old_byte']]):
            raise ValueError('repair byte does not match expected original')
        handle.seek(position)
        handle.write(bytes([recipe['old_byte'] ^ recipe['mask']]))
    shutil.copystat(source, output)
    after = video_packets(output)
    expected = hashes[:]; expected[packet] = recipe['fixed_packet_sha256']
    if [p['data_hash'].removeprefix('SHA256:') for p in after] != expected:
        raise ValueError('repaired packet fingerprint mismatch')
    if [(p.get('pts'),p.get('dts')) for p in before] != [(p.get('pts'),p.get('dts')) for p in after]:
        raise ValueError('video timestamps changed unexpectedly')
    # A single payload bit is the only byte changed. Audio, PES headers and
    # other compressed pictures retain their original bytes and timestamps.
    decoded = subprocess.run(['ffmpeg','-v','error','-i',str(output),'-map','0:v:0','-map','0:a:0',
                    '-f','null','-'], check=True, stderr=subprocess.PIPE)
    if decoded.stderr.strip():
        raise ValueError('repaired file still reports full-decode errors: '+decoded.stderr.decode(errors='replace')[:1000])
    report.write_text(json.dumps(dict(source_name=stem, file_byte_offset=position,
        packet_index=packet, packet_sha256=recipe['packet_sha256'],
        fixed_packet_sha256=recipe['fixed_packet_sha256'], xor_mask=recipe['mask'],
        bytes_changed=1, video_reencoded=False, audio_unchanged=True,
        timestamps_unchanged=True, full_decode_verified=True, reference='Compared against aligned newer DV capture'),indent=2)+'\n')
    print(f'[INFO] Repaired reviewed MPEG-2 bit at file byte {position}; audio and timing unchanged.',flush=True)
    return True


def repair(source, output, report, stem):
    with staged_output(output, report) as (candidate, candidate_report):
        return _repair(source, candidate, candidate_report, stem)


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('input',type=Path)
    p.add_argument('--source-name',required=True)
    p.add_argument('--output',type=Path,required=True)
    p.add_argument('--report',type=Path,required=True)
    p.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    a=p.parse_args()
    required = ("ffmpeg", "ffprobe")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        p.error("required command(s) not found: " + ", ".join(missing))
    try:
        repair(a.input,a.output,a.report,a.source_name)
    except (ValueError,OSError,KeyError,subprocess.CalledProcessError) as exc:
        p.exit(1,f'[ERROR] Known video repair failed: {exc}\n')


if __name__=='__main__': main()
