"""Read flat MP4 sample timing without scanning/decoding its media payload.

Only one normal-rate media edit (optionally preceded by empty edits) is
supported. Unsupported edit lists and fragmented movies fail explicitly.
AAC sample durations describe timestamp spacing, not decoded sample counts.
"""
from __future__ import annotations

import struct
from fractions import Fraction

import numpy as np


def boxes(data, start=0, end=None):
    end = len(data) if end is None else end
    while start < end:
        if end-start < 8:
            raise ValueError("truncated MP4 box header")
        size, kind = struct.unpack_from(">I4s", data, start)
        header = 8
        if size == 1:
            if end-start < 16:
                raise ValueError("truncated large MP4 box header")
            size = struct.unpack_from(">Q", data, start+8)[0]
            header = 16
        elif size == 0:
            size = end-start
        if size < header or start+size > end:
            raise ValueError("invalid MP4 box size")
        yield kind, data[start+header:start+size]
        start += size


def child(data, kind, required=True):
    found = [payload for tag, payload in boxes(data) if tag == kind]
    if len(found) == 1:
        return found[0]
    if not found and not required:
        return None
    raise ValueError(f"expected one MP4 {kind.decode()} box")


def movie_box(path):
    """Seek past mdat; read only moov (not a multi-gigabyte video payload)."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        end = f.tell()
        f.seek(0)
        while f.tell() < end:
            start = f.tell()
            head = f.read(8)
            if len(head) != 8:
                raise ValueError("truncated MP4")
            size, kind = struct.unpack(">I4s", head)
            header = 8
            if size == 1:
                extended = f.read(8)
                if len(extended) != 8:
                    raise ValueError("truncated MP4")
                size = struct.unpack(">Q", extended)[0]
                header = 16
            if size == 0:
                size = end-start
            if size < header or start+size > end:
                raise ValueError("invalid MP4 box size")
            if kind == b"moov":
                if size > 256 << 20:
                    raise ValueError("MP4 moov exceeds 256 MiB")
                return f.read(size-header)
            f.seek(start+size)
    raise ValueError("no MP4 moov box")


def timescale(header):
    if header[0] not in (0, 1):
        raise ValueError("unsupported MP4 timestamp version")
    rate = struct.unpack_from(">I", header, 20 if header[0] else 12)[0]
    if not rate:
        raise ValueError("zero MP4 timescale")
    return rate


def expanded_table(data, signed=False):
    if len(data) < 8:
        raise ValueError("truncated MP4 sample timing table")
    entries = struct.unpack_from(">I", data, 4)[0]
    if len(data) != 8+entries*8:
        raise ValueError("invalid MP4 sample timing table")
    pairs = np.frombuffer(data, dtype=">u4", offset=8).reshape(-1, 2).astype(np.int64)
    if not len(pairs) or np.any(pairs[:, 0] == 0):
        raise ValueError("empty MP4 sample timing run")
    if signed:
        pairs[:, 1] = np.where(pairs[:, 1] >= 2**31, pairs[:, 1]-2**32, pairs[:, 1])
    if int(pairs[:, 0].sum()) > 20_000_000:
        raise ValueError("MP4 timing table exceeds 20 million samples")
    return np.repeat(pairs[:, 1], pairs[:, 0])


def edit_offset(trak, movie_rate, track_rate):
    edit = child(trak, b"edts", False)
    if edit is None:
        return Fraction(0), 0, None
    elst = child(edit, b"elst")
    version = elst[0]
    if version not in (0, 1):
        raise ValueError("unsupported MP4 edit-list version")
    n = struct.unpack_from(">I", elst, 4)[0]
    fmt = ">Qqhh" if version else ">Iihh"
    width = struct.calcsize(fmt)
    if len(elst) != 8+n*width:
        raise ValueError("invalid MP4 edit list")
    empty, media = 0, None
    for i in range(n):
        duration, at, integer, fractional = struct.unpack_from(fmt, elst, 8+i*width)
        if (integer, fractional) != (1, 0):
            raise ValueError("non-unit MP4 edit rate")
        if at == -1 and media is None:
            empty += duration
        elif at >= 0 and media is None:
            media = (duration, at)
        else:
            raise ValueError("multiple/reordered media edits are unsupported")
    if media is None:
        raise ValueError("MP4 edit list has no media")
    duration, at = media
    return Fraction(empty, movie_rate)-Fraction(at, track_rate), at, Fraction(duration, movie_rate)


def read_timing(path):
    moov = movie_box(path)
    if child(moov, b"mvex", False) is not None:
        raise ValueError("fragmented MP4 timing is unsupported")
    movie_rate = timescale(child(moov, b"mvhd"))
    tracks = []
    for tag, trak in boxes(moov):
        if tag != b"trak":
            continue
        mdia = child(trak, b"mdia")
        handler = child(mdia, b"hdlr")[8:12]
        if handler not in (b"soun", b"vide"):
            continue
        rate = timescale(child(mdia, b"mdhd"))
        stbl = child(child(mdia, b"minf"), b"stbl")
        stts = child(stbl, b"stts")
        if stts[0] != 0:
            raise ValueError("unsupported MP4 decoding time version")
        durations = expanded_table(stts)
        if np.any(durations <= 0):
            raise ValueError("nonpositive MP4 sample duration")
        stsz = child(stbl, b"stsz")
        count = struct.unpack_from(">I", stsz, 8)[0]
        if count != len(durations):
            raise ValueError("MP4 sample size/timing counts disagree")
        dts = np.r_[0, np.cumsum(durations[:-1])]
        ctts = child(stbl, b"ctts", False)
        if ctts and ctts[0] not in (0, 1):
            raise ValueError("unsupported MP4 composition time version")
        offsets = expanded_table(ctts, signed=ctts[0] == 1) if ctts else np.zeros(len(dts), dtype=np.int64)
        if len(offsets) != count:
            raise ValueError("MP4 composition offset count differs")
        shift, media_start, edit_duration = edit_offset(trak, movie_rate, rate)
        pts = (dts + offsets) / rate + float(shift)
        tracks.append({"type": "audio" if handler == b"soun" else "video", "timescale": rate,
                       "pts": pts, "durations": durations, "media_start": media_start,
                       "edit_offset": shift, "edit_duration": edit_duration})
    return tracks
