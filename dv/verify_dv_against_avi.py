#!/usr/bin/env python3
"""Confirm that raw DV files hold exactly the picture and audio of the AVI they
were cut from, and name every AVI frame they leave out, before the AVI is
deleted.

Each DV frame is compared, DIF block by DIF block, with the AVI's own DV
packets: the header, video and audio blocks of every DIF sequence. The subcode
and VAUX blocks are not compared. FFmpeg's DV muxer ("-f dv") regenerates them
even under -c copy -- a 1970-01-01 date, a timecode of its own -- and a capture
passed through it is otherwise intact, so a difference there says nothing about
what was recorded. The audio compared is the audio embedded in each DV frame,
locked to its picture; an AVI's separate PCM track is not compared.

A DV that matches frame for frame can still be missing part of the AVI: a head
or tail trimmed off, or a stretch between two DVs cut from it. The whole AVI is
read, and every range of it that no DV holds is reported. Those frames exist
only in the AVI, so they fail the check unless --accept-uncovered says they
were left out on purpose.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import statistics
import subprocess
import sys
import time

__version__ = "1.0.0"

DIF = 80                          # bytes per DIF block
BLOCKS = 150                      # DIF blocks per sequence
SEQ_BYTES = DIF * BLOCKS          # 12,000: NTSC frames hold 10 sequences, PAL 12
ANCHORS = (300, 600)              # DV frames, past any blank lead-in, used to find a DV in the AVI
AUDIO_BLOCKS = tuple(6 + 16 * n for n in range(9))
PROGRESS_EVERY = 36000            # frames between progress lines (20 minutes of NTSC)
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")
FLAT_LUMA_STD = 3.0               # a picture this uniform (luma standard deviation, 90x60 decode) is flat
MEASURE_BATCH = 300               # uncovered frames decoded at a time


def die(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    raise SystemExit(1)


def usage_error(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    print("Try 'verify_dv_against_avi.py --help' for more information.", file=sys.stderr)
    raise SystemExit(2)


def parse_allow(text):
    """DV=N[,N...]: frames of the DV at path DV that a documented repair
    replaced. The last "=" separates the path from the frames."""
    name, sep, frames = text.rpartition("=")
    if not sep or not name or not frames:
        raise argparse.ArgumentTypeError(f"expected DV=FRAME[,FRAME...], got {text!r}")
    try:
        numbers = {int(f) for f in frames.split(",")}
    except ValueError:
        raise argparse.ArgumentTypeError(f"frames must be whole numbers, got {frames!r}") from None
    if min(numbers) < 0:
        raise argparse.ArgumentTypeError(f"frames must be zero or greater, got {frames!r}")
    return name, numbers


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="verify_dv_against_avi.py",
        usage="verify_dv_against_avi.py [OPTIONS] AVI DV [DV ...]",
        description="Confirm that each DV holds exactly the picture and embedded audio of the "
                    "AVI it was cut from, frame for frame, and name every AVI frame no DV holds, "
                    "before the AVI is deleted.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""\
What is compared
  Every frame of each DV against the AVI frame it came from: the header, video
  and audio DIF blocks. Subcode and VAUX are not compared: the DV muxer
  regenerates them (a 1970-01-01 date, its own timecode) without touching the
  picture or sound. The AVI is read with the data muxer, never the DV muxer.

Where a DV starts
  A DV trimmed at the head starts partway into the AVI. It is found by the
  picture of its frame 300 (or 600), past any blank lead-in, whose frames are
  identical and would match anywhere. Frames the trim removed from either end
  are not compared.

Several DVs from one AVI
  List them in the order they were cut. They are found and compared in one
  pass over the AVI.

Coverage
  The whole AVI is read. Every range of it that no DV holds -- a trimmed head
  or tail, a stretch between two DVs -- is named, and fails the check: those
  frames exist only in the AVI. Each range says what it holds: how many frames
  are flat (a blank picture) and silent (digital silence), and where any
  picture or sound is. --accept-uncovered accepts them, for ends that were
  trimmed off on purpose.

Pass
  A DV passes when it was found in the AVI, is a whole number of frames, and
  every frame was compared and matched. A frame given with --allow-frames must
  differ, and in video only: a documented repair that replaced its picture.
  The check passes when every DV passes and the AVI is covered (or its
  uncovered ranges accepted).

Exit status
  0  every DV passes
  1  a DV fails, or an input cannot be read
  2  usage error

Examples
  verify_dv_against_avi.py capture.avi capture.dv
  verify_dv_against_avi.py --accept-uncovered capture.avi capture_trimmed.dv
  verify_dv_against_avi.py --json result.json spliced.avi part1.dv part2.dv
  verify_dv_against_avi.py --allow-frames dv/part2_repaired.dv=114915 spliced.avi dv/part1.dv dv/part2_repaired.dv

Dependencies
  ffmpeg and ffprobe""")
    p.add_argument("avi", metavar="AVI", help="the capture AVI the DVs were made from")
    p.add_argument("dvs", metavar="DV", nargs="+", help="raw DV files cut from it, in order")
    p.add_argument("--allow-frames", metavar="DV=N[,N...]", type=parse_allow, action="append", default=[],
                   help="frames of the DV at path DV that a repair replaced; each must differ, in video only")
    p.add_argument("--accept-uncovered", action="store_true",
                   help="accept AVI frames that no DV holds (ends trimmed off on purpose); they are still listed")
    p.add_argument("--json", metavar="FILE", help="also write the full result for each DV to FILE")
    p.add_argument("-V", "--version", action="version", version=f"verify_dv_against_avi.py {__version__}")
    return p.parse_args(argv)


def probe(path, entries, stream=True):
    what = ["-select_streams", "v:0", "-show_entries", f"stream={entries}"] if stream \
        else ["-show_entries", f"format={entries}"]
    r = subprocess.run(["ffprobe", "-v", "error", *what, "-of", "default=nw=1:nk=1", path],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return r.stdout.strip().splitlines()


def frame_bytes_of(path):
    """Bytes per DV frame, from the stream's height: 120,000 NTSC, 144,000 PAL."""
    height = (probe(path, "height") or [""])[0]
    if height == "576":
        return 144000
    if height == "480":
        return 120000
    die(f"not a 525/60 or 625/50 DV stream: {path} (height {height or 'unknown'})")


class Layout:
    """Which DIF blocks of a frame are compared, and what each one is."""

    def __init__(self, frame_bytes):
        self.frame_bytes = frame_bytes
        self.seqs = frame_bytes // SEQ_BYTES
        self.compared = [b for b in range(BLOCKS) if b == 0 or b >= 6]      # header, audio, video
        self.picture = [b for b in range(6, BLOCKS) if b not in AUDIO_BLOCKS]

    def blocks(self, frame, block):
        return (frame[s * SEQ_BYTES + block * DIF:s * SEQ_BYTES + (block + 1) * DIF] for s in range(self.seqs))

    def samples(self, frame):
        """Audio samples the frame carries, from its AAUX source pack (0x50):
        a minimum for the system and rate plus the pack's AF_SIZE."""
        counts = []
        for s in range(self.seqs):
            for blk in AUDIO_BLOCKS:
                at = s * SEQ_BYTES + blk * DIF + 3
                if frame[at] == 0x50:
                    rate = {0: 48000, 1: 44100, 2: 32000}.get((frame[at + 4] >> 3) & 7)
                    base = {48000: 1580, 44100: 1452, 32000: 1053}.get(rate, 0) if self.seqs == 10 \
                        else {48000: 1896, 44100: 1742, 32000: 1264}.get(rate, 0)
                    counts.append(base + (frame[at + 1] & 0x3F))
        return max(set(counts), key=counts.count) if counts else 0

    def picture_hash(self, frame):
        h = hashlib.sha1()
        for s in range(self.seqs):
            base = s * SEQ_BYTES
            for b in self.picture:
                h.update(frame[base + b * DIF:base + (b + 1) * DIF])
        return h.digest()

    def differences(self, a, b):
        """(header, video, audio) DIF blocks that differ between two frames."""
        header = video = audio = 0
        for s in range(self.seqs):
            base = s * SEQ_BYTES
            for blk in self.compared:
                at = base + blk * DIF
                if a[at:at + DIF] != b[at:at + DIF]:
                    if blk == 0:
                        header += 1
                    elif blk in AUDIO_BLOCKS:
                        audio += 1
                    else:
                        video += 1
        return header, video, audio


class Uncovered:
    """What the AVI frames no DV holds contain: for each, whether its picture is
    flat and whether its embedded audio is digital silence (every sample of
    every audio stream zero). A trimmed head or tail is most often blank
    lead-in and flat grey silence; this says so, or shows where it is not,
    before --accept-uncovered.

    Frames arrive in AVI order and are decoded MEASURE_BATCH at a time; only a
    running tally per uncovered range is kept, so memory does not grow with
    the length of a range. A frame whose picture or audio could not be decoded
    completely is counted as not decoded -- never as flat or silent."""

    def __init__(self, layout):
        self.layout = layout
        self.batch = []                   # (AVI frame, bytes)
        self.ranges = []                  # one tally per run of consecutive AVI frames

    def feed(self, index, frame):
        self.batch.append((index, frame))
        if len(self.batch) >= MEASURE_BATCH:
            self.flush()

    def _run(self, blob, *args):
        r = subprocess.run(["ffmpeg", "-v", "fatal", "-f", "dv", "-i", "-", *args], input=blob,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return r.stdout if r.returncode == 0 else None

    def decode(self, blob):
        """(luma bytes or None, [(channels, s16le bytes or None)] or None): the
        batch's 90x60 grey pictures, and every embedded audio stream in full."""
        luma = self._run(blob, "-vf", "scale=90:60,format=gray", "-f", "rawvideo", "-")
        probed = subprocess.run(["ffprobe", "-v", "error", "-f", "dv", "-i", "-", "-select_streams", "a",
                                 "-show_entries", "stream=channels", "-of", "default=nw=1:nk=1"], input=blob,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=False)
        if probed.returncode != 0:
            return luma, None
        channels = [int(c) if c.strip().isdigit() else 0 for c in probed.stdout.decode().split()]
        return luma, [(ch, self._run(blob, "-map", f"0:a:{k}", "-f", "s16le", "-"))
                      for k, ch in enumerate(channels)]

    def flush(self):
        if not self.batch:
            return
        frames = [f for _, f in self.batch]
        luma, streams = self.decode(b"".join(frames))
        counts = [self.layout.samples(f) for f in frames]
        pictures_ok = luma is not None and len(luma) == 5400 * len(frames)
        # Every stream must decode, with exactly the samples the frames' AAUX
        # packs promise for its channel count; otherwise nothing is known.
        audio_ok = bool(streams) and all(ch > 0 and pcm is not None and len(pcm) == sum(counts) * ch * 2
                                         for ch, pcm in streams)
        at = [0] * len(streams or [])
        for n, (index, _) in enumerate(self.batch):
            flat = None
            if pictures_ok:
                flat = statistics.pstdev(luma[n * 5400:(n + 1) * 5400]) < FLAT_LUMA_STD
            silent = None
            if audio_ok:
                silent = True
                for k, (ch, pcm) in enumerate(streams):
                    size = counts[n] * ch * 2
                    silent = silent and not any(pcm[at[k]:at[k] + size])
                    at[k] += size
            self.tally(index, flat, silent)
        self.batch = []

    def tally(self, index, flat, silent):
        t = self.ranges[-1] if self.ranges and self.ranges[-1]["last"] == index - 1 else None
        if t is None:
            t = {"first": index, "last": index - 1, "flat": 0, "silent": 0, "picture_unknown": 0,
                 "audio_unknown": 0, "active": None}
            self.ranges.append(t)
        t["last"] = index
        t["flat"] += flat is True
        t["silent"] += silent is True
        t["picture_unknown"] += flat is None
        t["audio_unknown"] += silent is None
        if flat is False or silent is False:                  # picture or sound known to be there
            t["active"] = [t["active"][0] if t["active"] else index, index]

    def describe(self, first, last):
        """{frames, measured, flat, silent, picture_unknown, audio_unknown,
        active: [first, last] or None} for AVI frames first..last."""
        self.flush()
        out = {"frames": last - first + 1, "measured": 0, "flat": 0, "silent": 0, "picture_unknown": 0,
               "audio_unknown": 0, "active": None}
        for t in self.ranges:
            if t["last"] < first or t["first"] > last:
                continue
            out["measured"] += t["last"] - t["first"] + 1
            for key in ("flat", "silent", "picture_unknown", "audio_unknown"):
                out[key] += t[key]
            if t["active"]:
                a = out["active"]
                out["active"] = [min(a[0], t["active"][0]) if a else t["active"][0],
                                 max(a[1], t["active"][1]) if a else t["active"][1]]
        return out


def check_inputs(avi, dvs):
    for path in [avi, *dvs]:
        if not os.path.isfile(path):
            die(f"file not found: {path}")
    # The data muxer writes packets of any codec, so a stream that is not DV
    # would be cut into frame-sized pieces and compared as garbage.
    for path in [avi, *dvs]:
        codec = (probe(path, "codec_name") or [""])[0]
        if codec != "dvvideo":
            die(f"not a DV stream: {path} (video codec '{codec or 'unknown'}', expected 'dvvideo')")
    for dv in dvs:
        if "dv" not in (probe(dv, "format_name", stream=False) or [""])[0].split(","):
            die(f"not a raw DV file: {dv} (a DV inside a container is read with avi_to_dv.sh first)")
    frame_bytes = frame_bytes_of(avi)
    for dv in dvs:
        if frame_bytes_of(dv) != frame_bytes:
            die(f"{dv} is not the same DV standard as {avi}")
    return frame_bytes


def verify(avi, dvs, allowed, layout, outside, log=sys.stderr):
    """One result per DV, in order, from a single pass over the AVI. Every AVI
    frame no DV holds is handed to `outside` (an Uncovered) as it goes by."""
    fb = layout.frame_bytes
    proc = subprocess.Popen(["ffmpeg", "-v", "fatal", "-i", avi, "-map", "0:v:0", "-c:v", "copy",
                             "-an", "-f", "data", "-"], stdout=subprocess.PIPE, bufsize=64 << 20)
    results, ring, i = [], [], -1
    started = time.time()
    try:
        for dv in dvs:
            name = os.path.basename(dv)
            key = os.path.realpath(dv)
            size = os.path.getsize(dv)
            n = size // fb
            r = {"avi": avi, "dv": dv, "dv_frames": n, "whole_frames": size % fb == 0, "avi_start": None,
                 "compared": 0, "video_diff_frames": 0, "audio_diff_frames": 0, "header_diff_frames": 0,
                 "allowed_frames": sorted(allowed.get(key, ())), "allowed_frames_differing": [],
                 "dv_frames_past_avi_end": 0, "first_diffs": []}
            with open(dv, "rb", buffering=64 << 20) as fh:
                anchors = {}
                for k in [k for k in ANCHORS if k < n] or ([n // 2] if n else []):
                    fh.seek(k * fb)
                    anchors.setdefault(layout.picture_hash(fh.read(fb)), k)
                keep = max(anchors.values(), default=0) + 1
                start = None
                while start is None and anchors:
                    frame = proc.stdout.read(fb)
                    if len(frame) < fb:
                        break
                    i += 1
                    ring.append(frame)
                    if len(ring) > keep:
                        # Older than any start the anchors allow: not in this DV.
                        outside.feed(i - keep, ring.pop(0))
                    k = anchors.get(layout.picture_hash(frame))
                    if k is not None and k < len(ring):
                        start = i - k
                first_held = i - len(ring) + 1                    # AVI frame of ring[0]
                if start is None:
                    for n_, f in enumerate(ring):
                        outside.feed(first_held + n_, f)
                    ring = []
                    r["error"] = "not found in the AVI (its picture matches no AVI frame)"
                    results.append(r)
                    continue
                r["avi_start"] = start
                for n_, f in enumerate(ring[:start - first_held]):
                    outside.feed(first_held + n_, f)
                pending = ring[len(ring) - 1 - (i - start):]      # AVI frames start..i, already read
                ring = []
                fh.seek(0)
                for j in range(n):
                    if pending:
                        a = pending.pop(0)
                    else:
                        a = proc.stdout.read(fb)
                        if len(a) < fb:
                            r["dv_frames_past_avi_end"] = n - j
                            break
                        i += 1
                    d = fh.read(fb)
                    r["compared"] += 1
                    if a != d:
                        header, video, audio = layout.differences(a, d)
                        if header or video or audio:
                            if j in allowed.get(key, ()) and not header and not audio:
                                r["allowed_frames_differing"].append(j)
                            else:
                                r["header_diff_frames"] += header > 0
                                r["video_diff_frames"] += video > 0
                                r["audio_diff_frames"] += audio > 0
                                if len(r["first_diffs"]) < 50:
                                    r["first_diffs"].append({"dv_frame": j, "header_blocks": header,
                                                             "video_blocks": video, "audio_blocks": audio})
                    if (j + 1) % PROGRESS_EVERY == 0:
                        print(f"[INFO] {name}: {j + 1}/{n} frames, {time.time() - started:.0f} s",
                              file=log, flush=True)
            results.append(r)
        # The rest of the AVI, so its frames past the last DV are counted.
        while True:
            frame = proc.stdout.read(fb)
            if len(frame) < fb:
                break
            i += 1
            outside.feed(i, frame)
        proc.stdout.close()
        status = proc.wait()
    finally:
        if proc.poll() is None:              # stopped early by an error: do not leave it running
            proc.kill()
            proc.wait()
    return results, i + 1, status


def uncovered(results, avi_frames):
    """(first, last, where) for every AVI frame range that no DV holds."""
    spans = sorted((r["avi_start"], r["avi_start"] + r["compared"]) for r in results
                   if r["avi_start"] is not None)
    out, at = [], 0
    for start, end in spans:
        if start > at:
            out.append((at, start - 1, "head" if at == 0 else "between DVs"))
        at = max(at, end)
    if at < avi_frames:
        out.append((at, avi_frames - 1, "whole AVI" if at == 0 else "tail"))
    return out


def failures(r):
    why = []
    if r.get("error"):
        why.append(r["error"])
    if not r["whole_frames"]:
        why.append("not a whole number of frames (truncated)")
    if r["dv_frames_past_avi_end"]:
        why.append(f"{r['dv_frames_past_avi_end']} frame(s) run past the AVI's end")
    elif r["avi_start"] is not None and r["compared"] != r["dv_frames"]:
        why.append(f"compared {r['compared']} of {r['dv_frames']} frames")
    quiet = sorted(set(r["allowed_frames"]) - set(r["allowed_frames_differing"]))
    if quiet and r["avi_start"] is not None:
        why.append(f"allowed frame(s) {', '.join(map(str, quiet))} match the AVI: no repair shows there")
    diffs = [(r["video_diff_frames"], "video"), (r["audio_diff_frames"], "audio"), (r["header_diff_frames"], "header")]
    if any(n for n, _ in diffs):
        first = ", ".join(str(d["dv_frame"]) for d in r["first_diffs"][:10])
        why.append("frames differing in " + ", ".join(f"{what} {n}" for n, what in diffs if n)
                   + f" (first: {first})")
    return why


def main(argv=None):
    a = parse_args(argv)
    for tool in REQUIRED_TOOLS:
        if shutil.which(tool) is None:
            die(f"{tool} is required and was not found")
    paths = {os.path.realpath(d) for d in a.dvs}
    allowed = {}
    for path, frames in a.allow_frames:
        key = os.path.realpath(path)
        if key not in paths:
            usage_error(f"--allow-frames names {path!r}, which is not one of the DVs given")
        allowed.setdefault(key, set()).update(frames)
    if a.json and os.path.exists(a.json):
        die(f"output already exists: {a.json}")
    layout = Layout(check_inputs(a.avi, a.dvs))
    outside = Uncovered(layout)
    results, avi_frames, status = verify(a.avi, a.dvs, allowed, layout, outside)
    ok = True
    # A read that failed, or left packets out, can still hand back frames that
    # all match: the AVI must have been read whole, and to its own frame count.
    # The count to check against: the container's index, or for a raw DV its
    # size (every frame is the same size). Without either the read cannot be
    # confirmed complete, so it fails rather than passing unchecked.
    indexed = (probe(a.avi, "nb_frames") or [""])[0]
    if not indexed.isdigit() and "dv" in (probe(a.avi, "format_name", stream=False) or [""])[0].split(","):
        indexed = str(os.path.getsize(a.avi) // layout.frame_bytes)
    read_problem = ""
    if status != 0:
        read_problem = f"ffmpeg exited {status} while reading the AVI"
    elif not indexed.isdigit():
        read_problem = (f"its frame count is not recorded (ffprobe gives {indexed or 'nothing'}), "
                        "so the read cannot be confirmed complete")
    elif int(indexed) != avi_frames:
        read_problem = f"read {avi_frames} frames, but the AVI's index holds {indexed}"
    for r in results:
        why = failures(r)
        ok &= not why
        name = os.path.basename(r["dv"])
        if why:
            print(f"FAIL  {name}: " + "; ".join(why))
        elif read_problem:
            print(f"FAIL  {name}: not verified: {read_problem}")
        else:
            note = (f"; frame(s) {', '.join(map(str, r['allowed_frames_differing']))} differ in video "
                    "only, as allowed" if r["allowed_frames_differing"] else "")
            print(f"PASS  {name}: {r['compared']} frames, starting at AVI frame {r['avi_start']}{note}")
    gaps = uncovered(results, avi_frames)
    contents = [outside.describe(first, last) for first, last, _ in gaps]

    def told(first, last, where, c):
        unknown = [f"{n} {what} not decoded" for n, what in
                   ((c["frames"] - c["measured"], "frame(s)"), (c["picture_unknown"], "picture(s)"),
                    (c["audio_unknown"], "frame(s) of audio")) if n]
        what = f"{c['flat']} flat, {c['silent']} silent; " + (
            f"picture or sound at {c['active'][0]}-{c['active'][1]}" if c["active"] else
            "all flat and silent" if not unknown else "no picture or sound among those decoded")
        return f"{where} {first}-{last} ({c['frames']} frames: {what}" + "".join(f"; {u}" for u in unknown) + ")"
    if read_problem:
        ok = False
        print(f"FAIL  AVI: {read_problem}; nothing it was compared with is verified")
    elif not gaps:
        print(f"PASS  AVI: all {avi_frames} frames are in the DVs")
    else:
        where = "; ".join(told(first, last, w, c) for (first, last, w), c in zip(gaps, contents))
        if a.accept_uncovered:
            print(f"PASS  AVI: {avi_frames} frames; in no DV, accepted: {where}")
        else:
            ok = False
            print(f"FAIL  AVI: {avi_frames} frames; in no DV, so only in the AVI: {where} "
                  "(--accept-uncovered if they were left out on purpose)")
    if a.json:
        with open(a.json, "w", encoding="utf-8") as fh:
            json.dump({"avi": a.avi, "avi_frames": avi_frames, "avi_frames_indexed": indexed or None,
                       "read_status": status, "read_problem": read_problem or None,
                       "uncovered": [{"first": f, "last": l, "where": w, **c} for (f, l, w), c in zip(gaps, contents)],
                       "uncovered_accepted": bool(gaps) and a.accept_uncovered, "dvs": results},
                      fh, indent=1)
            fh.write("\n")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
