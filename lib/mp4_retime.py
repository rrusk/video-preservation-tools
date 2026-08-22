"""Transplant a timing schedule onto a generated, non-reordered MP4 probe.

The generated file must put moov last: replacing it cannot relocate mdat or
invalidate sample offsets. This is for disposable test signals, not repairs.
"""
from fractions import Fraction
import struct

import numpy as np

from mp4_timing import boxes, child, timescale


def box(tag, data):
    return struct.pack(">I4s", 8+len(data), tag)+data


def duration_header(data, value, track=False):
    data = bytearray(data)
    if data[0] not in (0, 1):
        raise ValueError("unsupported duration header version")
    at = (28 if data[0] else 20) if track else (24 if data[0] else 16)
    struct.pack_into(">Q" if data[0] else ">I", data, at, int(value))
    return bytes(data)


def stts(durations):
    durations = np.asarray(durations, dtype=np.int64)
    if not len(durations) or np.any(durations <= 0) or np.any(durations >= 2**32):
        raise ValueError("invalid generated packet durations")
    starts = np.r_[0, np.flatnonzero(np.diff(durations))+1]
    ends = np.r_[starts[1:], len(durations)]
    runs = np.column_stack((ends-starts, durations[starts])).astype(">u4")
    return box(b"stts", b"\0"*4+struct.pack(">I", len(runs))+runs.tobytes())


def edit_list(empty, media_start, visible_duration, movie_rate):
    rows = []
    for value in (empty*movie_rate, visible_duration*movie_rate):
        if value.denominator != 1:
            raise ValueError("movie timescale cannot represent requested edit exactly")
    if empty:
        rows.append((int(empty*movie_rate), -1, 1, 0))
    rows.append((int(visible_duration*movie_rate), media_start, 1, 0))
    payload = b"\x01\0\0\0"+struct.pack(">I", len(rows))
    payload += b"".join(struct.pack(">Qqhh", *row) for row in rows)
    return box(b"edts", box(b"elst", payload))


def retime_generated(path, schedules, movie_rate=240000):
    """Replace stts/edits/durations in a generated moov-last, B-frame-free MP4.

    Each schedule names type, timescale, integer durations, empty edit duration,
    media_start, visible_duration. PTS follows from these; ctts is refused.
    """
    with open(path, "r+b") as f:
        f.seek(0, 2)
        end = f.tell()
        f.seek(0)
        moov_at = None
        while f.tell() < end:
            at = f.tell()
            size, kind = struct.unpack(">I4s", f.read(8))
            header = 8
            if size == 1:
                size = struct.unpack(">Q", f.read(8))[0]
                header = 16
            if size < header or at+size > end:
                raise ValueError("invalid generated MP4")
            if kind == b"moov":
                if at+size != end:
                    raise ValueError("generated moov must be the last box")
                moov_at, moov = at, f.read(size-header)
                break
            f.seek(at+size)
        if moov_at is None:
            raise ValueError("generated file has no final moov")
        if movie_rate <= 0:
            raise ValueError("positive movie timescale required")
        durations = []
        tracks = []
        for tag, track in boxes(moov):
            if tag != b"trak":
                continue
            mdia = child(track, b"mdia")
            kind = child(mdia, b"hdlr")[8:12]
            name = {b"vide": "video", b"soun": "audio"}.get(kind)
            if name not in schedules:
                raise ValueError("unexpected generated track")
            target = schedules[name]
            if timescale(child(mdia, b"mdhd")) != target["timescale"]:
                raise ValueError("generated and requested track timescales differ")
            table = child(child(mdia, b"minf"), b"stbl")
            if child(table, b"ctts", False) is not None:
                raise ValueError("generated probe must have no reordered pictures")
            sample_count = struct.unpack_from(">I", child(table, b"stsz"), 8)[0]
            if sample_count != len(target["durations"]):
                raise ValueError(f"generated {name} count {sample_count} differs from schedule {len(target['durations'])}")
            new_table = b"".join(stts(target["durations"]) if k == b"stts" else box(k, v)
                                 for k, v in boxes(table))
            minf = child(mdia, b"minf")
            new_minf = b"".join(box(k, new_table if k == b"stbl" else v) for k, v in boxes(minf))
            new_mdia = b"".join(box(k, duration_header(v, int(np.sum(target["durations"])))
                                         if k == b"mdhd" else new_minf if k == b"minf" else v)
                                 for k, v in boxes(mdia))
            track_duration = (target["empty"]+target["visible_duration"])*movie_rate
            if track_duration.denominator != 1:
                raise ValueError("inexact track duration")
            durations.append(int(track_duration))
            replacement_edit = edit_list(target["empty"], target["media_start"],
                                          target["visible_duration"], movie_rate)
            children = []
            found_edit = False
            for k, v in boxes(track):
                if k == b"edts":
                    children.append(replacement_edit)
                    found_edit = True
                else:
                    children.append(box(k, duration_header(v, track_duration, True) if k == b"tkhd"
                                        else new_mdia if k == b"mdia" else v))
            if not found_edit:
                children.append(replacement_edit)
            tracks.append(box(b"trak", b"".join(children)))
        if len(tracks) != len(schedules):
            raise ValueError("generated track count differs from schedule")
        result, i = [], 0
        for k, v in boxes(moov):
            if k == b"trak":
                result.append(tracks[i]); i += 1
            else:
                if k == b"mvhd":
                    header = bytearray(v)
                    struct.pack_into(">I", header, 20 if header[0] else 12, movie_rate)
                    v = duration_header(header, max(durations))
                result.append(box(k, v))
        f.seek(moov_at)
        f.write(box(b"moov", b"".join(result)))
        f.truncate()
