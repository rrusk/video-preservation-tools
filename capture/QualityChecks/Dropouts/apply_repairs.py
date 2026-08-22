#!/usr/bin/env python3
"""
apply_repairs.py - The repairs you accepted on the repair previews
    (preview_repairs.py), made on copies of the captures: each tape's DV
    copied into the work folder as <stem>_repaired.dv, and every frame you
    called good from the neighbouring frames or from the other field
    repaired there in place -- its video alone; the rest of the frame
    (audio, timecode, recording date) as captured -- every other frame
    checked against the capture's own, byte for byte, for you to copy back
    beside the capture.

Each repair is the preview's own (preview_repairs.repaired_frames), made
again on the capture. A frame is not repaired when its fill is no longer
the one you gave the verdict on (the previews built again since, or its
marks or measuring requests changed), when the repair made now differs from
the still you saw by more than STILL_MATCH levels on the rows it fills, when
a verdict was given on a preview entry the finding no longer has (its
frames drawn otherwise since), or when an earlier repair already made it in
the capture being copied and it is still as that repair made it (a record
of that repair beside the capture, its output that file). A frame two
findings repair takes each one's rows -- their mean where both fill the same
rows -- and says so; its still in the artifacts is the one to look at.

The repaired picture is DV-encoded (ffmpeg's dvvideo) twice, as repaired
and as captured, and only the video segments whose bytes differ between the
two are taken from the repair, each with the frame's own DIF block ids: the
other segments -- most of the picture, for a few lines filled -- keep the
camcorder's bytes, and the frame's header, subcode, VAUX and audio blocks
are its own. A segment holds five macroblocks from across the frame, so the
other four of a segment taken are re-encoded from the frame's own decoded
picture: once, at DV's quality.

A tape goes through stages, kept in its state.json, so a run stopped --
Ctrl-C at any time, or a file named STOP in the work folder, after the tape
at hand -- takes up where it left off:

  copied     the capture copied to <work>/<tape>/<stem>_repaired.dv (a
             capture already named _repaired keeps its name), the SHA-256
             of every frame kept (source_frames.sha256.gz)
  rendered   each repaired frame made, kept with the frame as captured and
             a still of the two in the artifacts folder
  written    the repaired frames written into the copy, in place
  verified   every frame of the copy read again: those not repaired the
             capture's own, the repaired ones as made, nothing else changed
  returned   the copy put back beside the capture (by you) found to be the
             same, and the work folder's copy and artifacts folder deleted

A run stops after each tape it verifies, for you to copy the repaired DV and
its artifacts folder back; the next run checks the copy there -- the DV
frame for frame, the artifacts folder file for file -- deletes the work
folder's two, and goes on to the next tape (--keep-going goes on without
waiting). A tape whose frames to repair change while it is under way is
begun again from its copy, every frame made for it put back as captured
first; one with none left to repair is dropped, with its copy. Verdicts
count on the entries the previews hold as last built. It never writes to
the captures' drives.

The artifacts folder, <capture>-repair_<time>, belongs beside the capture:
repair_record.json (each frame repaired: how, from which findings and
verdicts, its rows, the video segments replaced, its SHA-256 as captured
and as repaired; the capture's and the repaired file's), README.md,
source_frames.sha256.gz, original/ and repaired/ (each frame byte-exact,
f<frame>.dv) and stills/. With it, `verify` checks a repaired file at any
time, and `backout` puts back the frames as captured -- all of them,
leaving the capture itself byte for byte, or those named.

`verify` passes a file whose every frame is the record's input or as the
record repaired it, and says how many are backed out: a file with repairs
undone one by one passes, and so does one with a later repair on top --
those frames it calls different, and fails. It never says a file is the
exact output of a repair; `archive-check` does, and nothing less is taken
for a copy in the archive.

Layers. A repaired file can be repaired again: a repair made on
<stem>_repaired.dv keeps the name, and leaves a record folder of its own
beside the others. Which records made a file as it is now is read from
their hashes alone, never their folders' times: the newest is the one
whose output SHA-256 is the file's, the one before it the record whose
output is that one's input, and so on back to a capture whose SHA-256 a
record keeps, or to a record of dv_replace_frames.sh's, which keeps the
SHA-256 of what it made but not of what it was made from (a legacy start:
that input's content was never recorded, and nothing here says it was).
Records not in that chain -- superseded by a later repair made from the
same capture, or made from this file into another -- are history, said to
be so, and change nothing. A later repair of the file made from it as it
is (or on top of one) is another matter: it was backed out, or the file is
a stale copy, and the records cannot tell which. Then `archive-check` and
`session start` take the file only with its state named, --record (the
newest repair it is meant to be the output of) or --unrepaired. Undo is
`backout`, the newest layer first: it reads every frame before writing
any, and writes nothing unless the file is the record's input or output,
frame by frame, and every frame to put back is kept whole in the record --
a later layer still in the file, and it names those to back out first.

A repair session takes one tape's repair from start to the archive:

  session start   --tape TAPE --dv FILE: the DV to repair named, never taken
                  from the findings tree (whose capture may be gone,
                  replaced by its repaired file). Read whole once: its
                  SHA-256, and from that its layers. Refused for a file
                  named by records none of which made it as it is (a stale
                  copy, a repair part backed out), a tape whose findings were
                  made on a capture not in its history, or a first repair
                  whose output name is taken. A session folder of its own:
                  session.json, previews/ (preview_repairs.py build
                  --session) and work/.
  session plan    what a run would repair, from the session's previews,
                  with every frame an earlier layer repaired listed -- left
                  as it is, unless named with --repair-again: a frame with
                  new damage in another part of it, previewed so
                  (preview_repairs.py build --session --repair-again N),
                  repaired on top, its record keeping the frame as it was.
  session run     the run, the copy of the DV checked against the
                  session's SHA-256 before anything is repaired. Verified,
                  it writes copy_back.sh into the session folder: `archive`
                  copies the DV and its record folder (rsync --ignore-times:
                  a repair keeps the file's size and modification time) and
                  ends with `session return`; `mirror DIR` copies both on
                  from there and ends with archive-check. Each remounts a
                  read-only drive read-write for its copy alone, read-only
                  again whatever happens.
  session return  the copy back checked: the DV's whole SHA-256 the
                  repair's output, its record folder file for file, the
                  record the file's newest layer (archive-check); then the
                  session is returned, and its work copy deleted.

Usage:
    apply_repairs.py plan     [--previews DIR] [--findings ROOT] [--tape TAPE ...] [--details]
    apply_repairs.py run      [--previews DIR] [--findings ROOT] [--work DIR] [--tape TAPE ...]
                              [--to DIR] [--keep-going]
    apply_repairs.py status   [--work DIR]
    apply_repairs.py verify   --dv FILE --record DIR
    apply_repairs.py backout  --dv FILE --record DIR [--frame N ...]
    apply_repairs.py archive-check --dv FILE [--record DIR | --unrepaired]
    apply_repairs.py session start  --tape TAPE --dv FILE [--record DIR | --unrepaired]
                                    [--findings ROOT] [--sessions DIR]
    apply_repairs.py session plan   --session DIR [--details] [--repair-again N ...]
    apply_repairs.py session run    --session DIR [--repair-again N ...]
    apply_repairs.py session return --session DIR
    apply_repairs.py session status [--session DIR] [--require STAGE] [--sessions DIR]
"""
from __future__ import annotations

import argparse
import contextlib
import csv
import filecmp
import glob
import gzip
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import preview_repairs as P                  # noqa: E402

bf, cu = P.bf, P.cu

__version__ = "1.0.0"

ROOT = os.environ.get("VIDEO_PRESERVATION_ROOT") or os.path.expanduser("~/VideoPreservation")
DEFAULT_PREVIEWS = os.path.join(ROOT, "repair_previews")
DEFAULT_FINDINGS = os.path.join(ROOT, "dropout_detections")
DEFAULT_WORK = os.path.join(ROOT, "dv_repairs")
DEFAULT_SESSIONS = os.path.join(ROOT, "repair_sessions")

FRAME_BYTES = cu.FRAME_BYTES
W, H = cu.W, cu.H
CW = W // 4                       # a yuv411p chroma plane's width
YUV_BYTES = W * H + 2 * CW * H
BLOCK = 80                        # a DIF block
SEQUENCES, VIDEO_PER_SEQUENCE, SEGMENT = 10, 135, 5
VIDEO_TYPE = 4                    # a DIF block's section type, video
STILL_MATCH = 4.0                 # levels: the repair made now and the preview still you judged, on the rows
                                  # filled -- the still a JPEG (quality 93), a little apart from what it shows
STILL_EDGE = 8                    # columns at either side of a still's picture left out of that: JPEG's blocks
                                  # straddle its edge and the marks beside it
LOW_PSNR = 30.0                   # dB: the repaired frame, decoded, against its repair on the rows filled --
                                  # said to be below
STAGES = ("copied", "rendered", "written", "verified", "returned")
VERDICT_HOW = {"frames": "from the neighbouring frames", "field": "from the other field"}
STATE = "state.json"
FRAMES_DONE = "frames.json"
MANIFEST = "source_frames.sha256.gz"
RECORD = "repair_record.json"
FSTAB = "/etc/fstab"              # a drive kept read-only is mounted "ro" here (or so now): read_only_drive
SESSION_WORK = "work"             # a session's work folder, in the session's folder
COPY_BACK = "copy_back.sh"        # written into the session folder once its repair is verified
SESSION_STAGES = ("started", *STAGES)


def say(*args) -> None:
    print(*args, flush=True)


class Refused(Exception):
    """A tape cannot be repaired as it stands."""


class PlanningProgress:
    """Show the current check even while decoding a finding takes a while."""

    interval = 5.0

    def __init__(self, log):
        self._log = log
        self.message = "loading previews and findings"
        self.stopped = threading.Event()
        self.lock = threading.Lock()

    def log(self, *args) -> None:
        with self.lock:
            self._log(*args)

    def update(self, message: str, announce: bool = False) -> None:
        with self.lock:
            self.message = message
            if announce:
                self._log(message)

    def __enter__(self):
        self.started = time.monotonic()
        self.log("Checking accepted repair previews (read-only)...")
        self.thread = threading.Thread(target=self.heartbeat, daemon=True)
        self.thread.start()
        return self

    def heartbeat(self) -> None:
        while not self.stopped.wait(self.interval):
            with self.lock:
                self._log(f"   Still checking: {self.message} ({int(time.monotonic() - self.started)}s elapsed)")

    def __exit__(self, *exc):
        self.stopped.set()
        self.thread.join()


# ---------------------------------------------------------------- DV frames

def video_block_offsets() -> list[int]:
    """Byte offsets in a frame of its 1350 video DIF blocks, in order: each
    DIF sequence a header, two subcode and three VAUX blocks, then nine
    times an audio block and fifteen video blocks."""
    out = []
    for s in range(SEQUENCES):
        base = s * 150 * BLOCK
        for v in range(VIDEO_PER_SEQUENCE):
            out.append(base + (6 + (v // 15) * 16 + 1 + v % 15) * BLOCK)
    return out


VIDEO_OFFSETS = video_block_offsets()


def check_layout(frame: bytes) -> None:
    """A raw NTSC DV frame, its video blocks where VIDEO_OFFSETS has them --
    or ValueError."""
    if len(frame) != FRAME_BYTES:
        raise ValueError(f"a frame of {len(frame)} bytes, not {FRAME_BYTES}")
    video = {o for o in range(0, FRAME_BYTES, BLOCK) if frame[o] >> 5 == VIDEO_TYPE}
    if video != set(VIDEO_OFFSETS):
        raise ValueError("the frame's video DIF blocks are not where NTSC DV has them")


def splice(original: bytes, as_captured: bytes, as_repaired: bytes) -> tuple[bytes, list[int]]:
    """`original` (the camcorder's frame) with the payload of each video
    segment whose encodes differ -- `as_captured`, the frame's own decoded
    picture encoded; `as_repaired`, the repaired one -- taken from
    `as_repaired`, the frame's DIF block ids kept. (the frame, the segments
    taken)"""
    out, taken = bytearray(original), []
    for k in range(0, len(VIDEO_OFFSETS), SEGMENT):
        blocks = VIDEO_OFFSETS[k:k + SEGMENT]
        if any(as_captured[o:o + BLOCK] != as_repaired[o:o + BLOCK] for o in blocks):
            for o in blocks:
                out[o + 3:o + BLOCK] = as_repaired[o + 3:o + BLOCK]
            taken.append(k // SEGMENT)
    return bytes(out), taken


def same_but_video(a: bytes, b: bytes) -> bool:
    """Whether two frames have the same header, subcode, VAUX and audio
    blocks, and the same DIF block ids throughout."""
    video = set(VIDEO_OFFSETS)
    return all(a[o:o + BLOCK] == b[o:o + BLOCK] if o not in video else a[o:o + 3] == b[o:o + 3]
               for o in range(0, FRAME_BYTES, BLOCK))


def ffmpeg(args: list[str], data: bytes) -> bytes:
    got = subprocess.run(["ffmpeg", "-v", "error", *args], input=data, capture_output=True)
    if got.returncode:
        raise RuntimeError(f"ffmpeg {' '.join(args)}: {got.stderr.decode(errors='replace').strip()}")
    return got.stdout


def decode_yuv(frame: bytes):
    """A DV frame's picture as its yuv411p planes (Y, U, V)."""
    import numpy as np
    raw = ffmpeg(["-f", "dv", "-i", "pipe:0", "-pix_fmt", "yuv411p", "-f", "rawvideo", "pipe:1"], frame)
    if len(raw) != YUV_BYTES:
        raise RuntimeError(f"a DV frame decoded to {len(raw)} bytes, not {YUV_BYTES}")
    a = np.frombuffer(raw, np.uint8)
    return [a[:W * H].reshape(H, W), a[W * H:W * H + CW * H].reshape(H, CW), a[W * H + CW * H:].reshape(H, CW)]


def rgb_to_yuv(rgb):
    """A picture (as cu.rgb_frames decodes one) as yuv411p planes."""
    import numpy as np
    raw = ffmpeg(["-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-i", "pipe:0",
                  "-pix_fmt", "yuv411p", "-f", "rawvideo", "pipe:1"], np.ascontiguousarray(rgb, np.uint8).tobytes())
    a = np.frombuffer(raw, np.uint8)
    return [a[:W * H].reshape(H, W), a[W * H:W * H + CW * H].reshape(H, CW), a[W * H + CW * H:].reshape(H, CW)]


def encode_dv(planes) -> bytes:
    """yuv411p planes as one DV frame (ffmpeg's dvvideo, interlaced DCT
    where it serves)."""
    import numpy as np
    raw = b"".join(np.ascontiguousarray(p, np.uint8).tobytes() for p in planes)
    out = ffmpeg(["-f", "rawvideo", "-pix_fmt", "yuv411p", "-s", f"{W}x{H}", "-r", "30000/1001", "-i", "pipe:0",
                  "-frames:v", "1", "-c:v", "dvvideo", "-flags", "+ildct", "-f", "rawvideo", "pipe:1"], raw)
    if len(out) != FRAME_BYTES:
        raise RuntimeError(f"ffmpeg's DV frame is {len(out)} bytes, not {FRAME_BYTES}")
    return out


def decode_rgb(frames: list[bytes]) -> list:
    import numpy as np
    raw = ffmpeg(["-f", "dv", "-i", "pipe:0", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"], b"".join(frames))
    size = W * H * 3
    return [np.frombuffer(raw[k * size:(k + 1) * size], np.uint8).reshape(H, W, 3) for k in range(len(frames))]


def psnr(a, b) -> float | None:
    """Their PSNR in dB, at most 99.99 (the same); None for no pixels."""
    import numpy as np
    if a.size == 0:
        return None
    mse = float(np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2))
    return 99.99 if mse == 0 else min(99.99, round(10 * np.log10(255 ** 2 / mse), 2))


def read_frame(path: str, frame: int) -> bytes:
    with open(path, "rb") as fh:
        fh.seek(frame * FRAME_BYTES)
        data = fh.read(FRAME_BYTES)
    if len(data) != FRAME_BYTES:
        raise RuntimeError(f"frame {frame} of {path} could not be read whole")
    return data


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def frame_hashes(path: str, log=say, what: str = "", whole=None) -> list[str]:
    """The SHA-256 of every frame of a raw DV file, read through once --
    and of the whole file in `whole` (a hashlib object), given one."""
    total = os.path.getsize(path) // FRAME_BYTES
    out, step = [], max(1, total // 10)
    with open(path, "rb") as fh:
        for n in range(total):
            data = fh.read(FRAME_BYTES)
            out.append(sha(data))
            if whole is not None:
                whole.update(data)
            if what and n and n % step == 0:
                log(f"   {what}: {100 * n // total}%")
    return out


def file_sha256(path: str, log=say, what: str = "") -> str:
    """The SHA-256 of a whole file, read through once."""
    whole = hashlib.sha256()
    size, done, step = os.path.getsize(path), 0, 0
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(64 * FRAME_BYTES), b""):
            whole.update(chunk)
            done += len(chunk)
            if what and size and done * 10 // size > step and done < size:
                step = done * 10 // size
                log(f"   {what}: {100 * done // size}%")
    return whole.hexdigest()


def write_manifest(path: str, hashes: list[str]) -> None:
    with gzip.open(path + ".tmp", "wt", encoding="ascii") as fh:
        fh.write("".join(h + "\n" for h in hashes))
    os.replace(path + ".tmp", path)


def read_manifest(path: str) -> list[str]:
    with gzip.open(path, "rt", encoding="ascii") as fh:
        return fh.read().split()


def write_json(path: str, data) -> None:
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(path + ".tmp", path)


def write_bytes(path: str, data: bytes) -> None:
    with open(path + ".tmp", "wb") as fh:
        fh.write(data)
    os.replace(path + ".tmp", path)


def runs_of(rows) -> list[list[int]]:
    out: list[list[int]] = []
    for y in sorted(rows):
        if out and y == out[-1][1] + 1:
            out[-1][1] = y
        else:
            out.append([y, y])
    return out


def spans(rows) -> str:
    """Rows as runs: of both fields "a-b", of one field's lines "a-b (even
    lines)"."""
    rows = sorted(set(rows))
    out, k = [], 0
    while k < len(rows):
        j = k
        step = rows[k + 1] - rows[k] if k + 1 < len(rows) and rows[k + 1] - rows[k] in (1, 2) else 0
        while step and j + 1 < len(rows) and rows[j + 1] - rows[j] == step:
            j += 1
        a, b = rows[k], rows[j]
        out.append(str(a) if a == b else f"{a}-{b}" + (f" ({'even' if a % 2 == 0 else 'odd'} lines)" if step == 2 else ""))
        k = j + 1
    return ", ".join(out) or "none"


def at(frame: int) -> str:
    s = frame * 1001 / 30000
    return f"{int(s // 3600):02d}:{int(s % 3600 // 60):02d}:{s % 60:06.3f}"


def output_name(source: str) -> str:
    stem = os.path.splitext(os.path.basename(source))[0]
    return f"{stem}.dv" if stem.endswith("_repaired") else f"{stem}_repaired.dv"


# ---------------------------------------------------------------- planning

def earlier_records(source: str) -> list[tuple[str, dict]]:
    """The repair records beside a capture (any `*-repair_*` folder in its
    folder), each (path, record)."""
    out = []
    for path in sorted(glob.glob(os.path.join(glob.escape(os.path.dirname(source)), "*-repair_*", RECORD))):
        with contextlib.suppress(OSError, ValueError):
            with open(path, encoding="utf-8") as fh:
                out.append((path, json.load(fh)))
    return out


def record_frames(r: dict) -> list[int]:
    if "frames" in r:
        return sorted(int(f["frame"]) for f in r["frames"])
    return list(range(int(r["original_start_frame"]), int(r["original_end_frame"]) + 1))


def record_paths(r: dict) -> tuple[str, str]:
    """(the capture a record's repair was made on, the file it made)."""
    if "frames" in r:
        return str((r.get("source") or {}).get("path") or ""), str((r.get("output") or {}).get("name") or "")
    return str(r.get("original") or ""), str(r.get("output") or "")


def earlier_on(dv: str, out: str) -> dict:
    """The earlier repairs beside a capture, as they bear on repairing it:
    {"protected": {frame: record path} -- frames an earlier repair made in
    this very file and that still hold it: as a record of this tool's says it
    made them (one backed out to the capture's is free to be repaired again),
    or every frame a record of dv_replace_frames.sh's names, which holds no
    frame's hash -- "unknown": [(frame, record path)] -- a frame such
    repairs made here that is now neither as any of them made it nor as
    captured --
    "supersedes": [record paths] -- repairs made on this capture into a file
    of the name a repair now makes, `out`}."""
    got: dict = {"protected": {}, "unknown": [], "supersedes": []}
    made_here: dict[int, list[tuple[str, str, str]]] = {}
    for path, r in earlier_records(dv):
        made_on, made = record_paths(r)
        if made and os.path.realpath(os.path.join(os.path.dirname(made_on or dv), os.path.basename(made))) \
                == os.path.realpath(dv):
            if "frames" not in r:
                for f in record_frames(r):
                    got["protected"][f] = path
                continue
            for fr in r["frames"]:
                made_here.setdefault(int(fr["frame"]), []).append((path, fr["repaired_sha256"], fr["original_sha256"]))
        elif made_on and os.path.realpath(made_on) == os.path.realpath(dv) and os.path.basename(made) == out:
            got["supersedes"].append(path)
    # A frame repaired here more than once -- backed out, repaired again --
    # is held by the repair it is as now, free when it is as captured, and
    # neither only when no record made it so.
    for f, records in sorted(made_here.items()):
        if f in got["protected"]:
            continue
        now = sha(read_frame(dv, f))
        holding = [path for path, repaired, _ in records if repaired == now]
        if holding:
            got["protected"][f] = holding[-1]
        elif not any(original == now for _, _, original in records):
            got["unknown"].append((f, records[-1][0]))
    return got


def record_layer(path: str, r: dict) -> dict:
    """A repair record (`path`, its repair_record.json) as a layer of the
    file it made: {"record": its folder, "name": the folder's name,
    "version", "input_name", "input_sha256" (None for dv_replace_frames.sh's,
    which keeps none), "output_name", "output_sha256", "frames", "total"
    (the file's frames, or None), "supersedes": the folders it says it
    replaces, by name} -- or KeyError, TypeError or ValueError for a record
    that is not one."""
    made_on, made = record_paths(r)
    v2 = "frames" in r
    source = r.get("source") or {}
    return {"record": os.path.dirname(path), "name": os.path.basename(os.path.dirname(path)),
            "version": 2 if v2 else 1, "input_name": os.path.basename(made_on),
            "input_sha256": source.get("sha256") if v2 else None, "output_name": os.path.basename(made),
            "output_sha256": (r.get("output") or {}).get("sha256") if v2 else r.get("output_sha256"),
            "frames": record_frames(r), "total": source.get("frames") if v2 else r.get("original_total_frames"),
            "supersedes": [os.path.basename(os.path.dirname(str(p))) for p in r.get("supersedes") or []]}


def layers_of(dv: str, sha256: str) -> dict:
    """The repairs that made `dv` what it is (its SHA-256 `sha256`), from
    the records beside it, by their hashes alone: {"chain": [layers,
    record_layer's, newest first -- the record whose output is the file,
    then the record whose output is that one's input, and so on], "start":
    "new" (no record knows the file: a first repair) | "recorded" (the
    oldest layer's input, or the file itself, has its SHA-256 in a record)
    | "legacy" (the oldest is dv_replace_frames.sh's, which keeps no input
    SHA-256) | "incomplete" (the oldest layer's input, or the file itself,
    is named as a repair's output -- <stem>_repaired.dv -- and no record
    beside it made it: a record folder missing), "inactive": [(layer, why)]
    -- records of this file or of the files in its chain that are not in
    the chain -- "later": [folder names, newest first, of repairs made from
    the file as it is, into a file of its name, and of those made on top of
    them: backed out, or the file a stale copy, which its records alone
    cannot tell], "made_from_this": [those of them made from the file as it
    is], "unread": [folder names of records that cannot be read as repair
    records]}. Refused for a file
    named as the output of records none of which made it as it is, or of
    more than one record's output, or with a record of another length in
    its chain."""
    name, frames = os.path.basename(dv), os.path.getsize(dv) // FRAME_BYTES
    layers, unread = [], []
    for path, r in earlier_records(dv):
        try:
            layers.append(record_layer(path, r))
        except (KeyError, TypeError, ValueError):
            unread.append(os.path.basename(os.path.dirname(path)))

    def made(h: str) -> list[dict]:
        return [x for x in layers if x["output_sha256"] == h]

    chain: list[dict] = []
    newest = made(sha256)
    if len(newest) > 1:
        raise Refused(f"{dv}: {len(newest)} records each say they made this very file "
                      f"({', '.join(x['name'] for x in newest)}): which is its newest repair cannot be told")
    if newest:
        start, x = "recorded", newest[0]
        while True:
            chain.append(x)
            if x["input_sha256"] is None:
                start = "legacy"
                break
            before = made(x["input_sha256"])
            if not before:
                if x["input_name"].endswith("_repaired.dv"):
                    start = "incomplete"
                break
            if len(before) > 1 or before[0] in chain:
                raise Refused(f"{dv}: the input of {x['name']} is the output of "
                              f"{', '.join(y['name'] for y in before)}: its history cannot be told")
            x = before[0]
    else:
        fed = [x for x in layers if x["input_sha256"] == sha256]
        named = [x for x in layers if x["output_name"] == name]
        if named and not fed:
            raise Refused(f"{dv} is the output of {', '.join(x['name'] for x in named)} by name, but not as any "
                          f"of them made it: its SHA-256, {sha256}, is none of theirs, nor any record's input. A "
                          "stale copy, or a repair part backed out: check it against the newest with `verify`, "
                          "and finish or undo that first")
        start = "recorded" if fed else "incomplete" if name.endswith("_repaired.dv") else "new"
    for x in chain:
        if x["total"] is not None and int(x["total"]) != frames:
            raise Refused(f"{dv} has {frames} frames; {x['name']}, in its history, repaired a file of {x['total']}")
    direct = [y["name"] for y in layers if y["input_sha256"] == sha256 and y["output_name"] == name]
    later, outputs = list(direct), {y["output_sha256"] for y in layers if y["name"] in direct}
    grown = True
    while grown:
        grown = False
        for y in layers:
            if y["name"] not in later and y["output_name"] == name and y["input_sha256"] in outputs - {None}:
                later.append(y["name"])
                outputs.add(y["output_sha256"])
                grown = True
    names = {name} | {x["input_name"] for x in chain}
    by = {s: x["name"] for x in layers for s in x["supersedes"] if s != x["name"]}
    inactive = []
    for y in layers:
        if y in chain or (y["output_name"] not in names and y["input_name"] not in names):
            continue
        if y["name"] in later:
            why = ("a later repair of this file, made from it as it is now" if y["name"] in direct
                   else "a later repair of this file, made on top of another") + \
                ": backed out, or this copy is stale"
        elif y["name"] in by:
            why = f"superseded by {by[y['name']]}"
        elif y["input_sha256"] == sha256:
            why = f"made from this file as it is now, into {y['output_name']}"
        else:
            why = "not in this file's history by SHA-256"
        inactive.append((y, why))
    return {"chain": chain, "start": start, "inactive": inactive, "later": later[::-1], "made_from_this": direct,
            "unread": unread}


def state_problem(dv: str, layers: dict, record: str | None = None, unrepaired: bool = False) -> str:
    """Why `dv` (its layers, layers_of) is not the state named -- the
    output of `record` as its newest repair, or no repair's output
    (`unrepaired`) -- said; "" when it is. Named nothing, it is taken as it
    is unless later repairs of it are beside it: then its state must be
    named, its records alone not telling a repair backed out from a stale
    copy."""
    chain = layers["chain"]
    newest = chain[0]["name"] if chain else "none -- no record made it"
    if unrepaired and chain:
        return f"{dv} is the output of {chain[0]['name']}, not a file no repair made"
    if record and (not chain or os.path.realpath(chain[0]["record"]) != os.path.realpath(record)):
        return f"{dv} is not the file {os.path.basename(os.path.normpath(record))} made: its newest repair is {newest}"
    if layers["later"] and not (record or unrepaired):
        return (f"{dv} is " + (f"exactly the output of {chain[0]['name']}" if chain else "no repair's output")
                + f", but later repairs of it are beside it ({', '.join(layers['later'])}): they were backed out, "
                "or this copy is stale, and the records alone cannot tell which. If it is meant to be as it is, "
                "name that state: " + (f"--record {chain[0]['record']}" if chain else "--unrepaired"))
    return ""


def made_by(source: str, sha256: str) -> str | None:
    """The record folder beside `source` (by name) whose repair made a file
    of SHA-256 `sha256` -- the layer a repair made on that file follows --
    or None: none did, or more than one says so."""
    found = []
    for path, r in earlier_records(source):
        with contextlib.suppress(KeyError, TypeError, ValueError):
            if record_layer(path, r)["output_sha256"] == sha256:
                found.append(os.path.basename(os.path.dirname(path)))
    return found[0] if len(found) == 1 else None


def chain_protected(folder: str, chain: list[dict]) -> dict[int, str]:
    """Each frame a layer of `chain` (layers_of, newest first) repaired,
    with that layer's record (its repair_record.json in `folder`) -- the
    newest's where more than one did. Frames as the layers made them: the
    file is the newest's output, each layer's input the one before's."""
    out: dict[int, str] = {}
    for x in reversed(chain):
        for f in x["frames"]:
            out[f] = os.path.join(folder, x["name"], RECORD)
    return out


def moments(frames, limit: int = 0) -> str:
    """Frames as times and numbers: "0:00:14.281 (f428), ..." -- the first
    `limit` of them and how many more, given one."""
    frames = sorted(frames)
    shown = frames[:limit] if limit else frames
    text = ", ".join(f"{at(f)} (f{f})" for f in shown)
    return text + (f" and {len(frames) - len(shown)} more" if len(shown) < len(frames) else "")


def history_lines(dv: str, sha256: str, layers: dict) -> list[str]:
    """What layers_of found, said: the layers newest first, how the history
    starts, and the records left out of it."""
    chain = layers["chain"]
    lines = [f"   SHA-256 {sha256}"]
    if not chain:
        lines.append("   No repair record made this file: " + {
            "recorded": "it is the input a record keeps the SHA-256 of.",
            "incomplete": "yet it is named as a repair's output. Its record folder is missing.",
        }.get(layers["start"], "a first repair; this SHA-256 is its input's, read now."))
    else:
        lines.append(f"   Made by {len(chain)} repair(s), newest first (each record's output is the file "
                     "after it, by SHA-256):")
        for x in chain:
            lines.append(f"     {x['name']}: {len(x['frames'])} frame(s), {moments(x['frames'], 6)}")
            lines.append(f"       made from {x['input_name']}" + (
                f", SHA-256 {x['input_sha256']}" if x["input_sha256"] else ", whose SHA-256 it does not keep"))
        if layers["start"] == "legacy":
            lines.append(f"   Legacy start: {chain[-1]['name']} is a dv_replace_frames.sh record. It keeps the SHA-256 "
                         f"of the file it made, not of {chain[-1]['input_name']}, which it was made from: that "
                         "file's content was never recorded, and is taken as it was.")
        if layers["start"] == "incomplete":
            lines.append(f"   Incomplete: {chain[-1]['input_name']}, which {chain[-1]['name']} was made from, is named "
                         "as a repair's output, and the record that made it is not here.")
    for y, why in layers["inactive"]:
        lines.append(f"   Not in this file's history: {y['name']} -- {why}")
    for name in layers["unread"]:
        lines.append(f"   [WARN] {name}: its {RECORD} cannot be read as a repair record")
    return lines


def frame_of_key(key: str) -> int | None:
    """The frame a preview entry's key names (a finding's frames keyed
    apart), or None."""
    head, _, last = key.rpartition(" f")
    return int(last) if head and last.isdigit() else None


def merge_parts(captured, parts: list[dict]):
    """A frame repaired by one finding or more (`parts`: each {"rgb", "rows"}):
    each one's rows its own, the mean of theirs where more than one fills
    the same row. (the picture, the rows filled, the rows more than one
    filled)"""
    import numpy as np
    out = captured.astype(np.float64)
    count = np.zeros(H, int)
    total = np.zeros_like(out)
    for p in parts:
        rows = sorted(p["rows"])
        total[rows] += p["rgb"][rows]
        count[rows] += 1
    filled = np.flatnonzero(count)
    out[filled] = total[filled] / count[filled][:, None, None]
    return np.clip(np.rint(out), 0, 255).astype(np.uint8), set(filled.tolist()), set(np.flatnonzero(count > 1).tolist())


def still_apart(previews: str, entry: dict, verdict: str, rgb, rows) -> float:
    """How far the repair made now is from the preview still you judged
    (`entry`'s side-by-side still, the panel of `verdict`) on `rows`: the
    mean difference, STILL_EDGE columns at either side left out; inf
    without the still."""
    import numpy as np
    from PIL import Image
    path = os.path.join(previews, "stills", entry["tape"], entry["pair"])
    try:
        still = np.asarray(Image.open(path).convert("RGB")).astype(np.int16)
    except OSError:
        return float("inf")
    side = P.MARK_MARGIN + W + P.MARK_MARGIN
    j = 1 if verdict == "frames" else 2
    x0 = j * (side + cu.PAIR_GAP) + P.MARK_MARGIN
    rows = sorted(rows)
    if not rows:
        return 0.0
    panel = still[cu.LABEL_BAND:cu.LABEL_BAND + H, x0:x0 + W]
    if panel.shape[:2] != (H, W):
        return float("inf")
    e = STILL_EDGE
    return round(float(np.abs(panel[rows, e:W - e] - rgb[rows, e:W - e].astype(np.int16)).mean()), 2)


def previews_read(previews: str) -> tuple[set[str], dict[str, dict]]:
    """(the entries the previews hold as last built -- items.json's keys --,
    the verdicts given -- reviews.tsv). Either missing, unreadable, or not
    what preview_repairs.py writes, raises Refused: never read as no
    verdicts, which would drop a tape under way. A reviews.tsv of its header
    alone is every verdict taken back on the page, and holds."""
    path = os.path.join(previews, "items.json")
    try:
        with open(path, encoding="utf-8") as fh:
            items = json.load(fh)
        built = {str(i["key"]) for i in items}
    except (OSError, ValueError, TypeError, KeyError) as exc:
        raise Refused(f"the previews' {path} cannot be read ({exc}): build the previews, or name them "
                      "with --previews") from exc
    if not isinstance(items, list) or not built:
        raise Refused(f"the previews' {path} holds no entries: build the previews, or name them with --previews")
    path = os.path.join(previews, P.REVIEWS)
    try:
        with open(path, encoding="utf-8") as fh:
            head = fh.readline().rstrip("\n").split("\t")
        reviews = P.read_reviews(previews)
    except (OSError, ValueError, KeyError, csv.Error) as exc:
        raise Refused(f"the verdicts, {path}, cannot be read ({exc})") from exc
    if not {"key", "verdict", "fill"} <= set(head):
        raise Refused(f"the verdicts, {path}, are not what the review page writes: nothing is taken for no verdict")
    return built, reviews


def plan_tapes(findings: str, previews: str, tapes=None, log=say, session: dict | None = None,
               again=()) -> dict[str, dict]:
    """What a run repairs on each tape (or those named): {tape: {"dv", "out",
    "frames": [{"frame", "parts": [{"finding", "key", "verdict", "fill_id",
    "time", "rows", "rgb", "apart"}], "rows", "overlap", "rgb",
    "captured"}], "refused": [(frame, finding, why)], "kept": [(frame,
    record)], "again": [(frame, record)], "protected": {frame: record},
    "supersedes": [record paths], "digest"}}. Each finding is made again
    (preview_repairs.repaired_frames) and each frame you called good is
    taken as its preview showed it -- the fill the verdict was on, the
    picture within STILL_MATCH of the still -- or refused, with why. A frame
    an earlier repair made in the file is kept as it is ("kept"), or, named
    in `again`, repaired on top ("again"). For a repair session
    (session.json's), its tape and DV alone, the frames its layers made
    (layers_of) the earlier repairs, and "input_sha256" what its copy must
    be."""
    with PlanningProgress(log) as progress:
        return checked_plans(findings, previews, tapes, progress.log, progress, session, again)


def session_earlier(s: dict) -> dict:
    """earlier_on for a session's DV, from the layers its SHA-256 named when
    the session began: the frames they made, nothing unknown (the file is
    the newest layer's output, whole), and the later repairs made from it
    as it is -- backed out, as the session's start named its state -- the
    repairs superseded."""
    folder = os.path.dirname(s["dv"])
    return {"protected": chain_protected(folder, s["layers"]), "unknown": [],
            "supersedes": [os.path.join(folder, name, RECORD) for name in s.get("made_from_this", [])]}


def checked_plans(findings: str, previews: str, tapes, log, progress: PlanningProgress,
                  session: dict | None = None, again=()) -> dict[str, dict]:
    import numpy as np
    # The entries the previews hold as last built: a verdict is on one of
    # those, those a build since replaced no longer shown, nor counted.
    built, reviews = previews_read(previews)
    items, _ = P.prepared(findings, previews, again)
    by_tape: dict[str, list[dict]] = {}
    for i in items:
        if tapes is None or i["tape"] in tapes:
            by_tape.setdefault(i["tape"], []).append(i)
    out = {}
    for tape_number, (tape, mine) in enumerate(sorted(by_tape.items()), 1):
        selected = []
        for item in mine:
            accepted = {k for k in [item["key"]] + [k for k in reviews if k.startswith(item["key"] + " f")]
                        if k in built and (reviews.get(k) or {}).get("verdict") in VERDICT_HOW}
            if accepted:
                selected.append((item, accepted))
        label = f"tape {tape_number}/{len(by_tape)}: {tape}"
        progress.update(f"Checking {label} ({len(selected)} accepted finding(s))", announce=True)
        dv = mine[0]["dv"]
        plan = {"dv": dv, "out": output_name(dv), "frames": [], "refused": [], "kept": [], "again": [],
                "asked_again": sorted(set(again))}
        if session and os.path.realpath(dv) != os.path.realpath(session["dv"]):
            raise Refused(f"the previews {previews} are drawn from {dv}, not the session's DV {session['dv']}")
        earlier = session_earlier(session) if session else earlier_on(dv, plan["out"])
        protected, plan["supersedes"] = earlier["protected"], earlier["supersedes"]
        plan["protected"] = protected
        if session:
            plan["input_sha256"] = session["input"]["sha256"]
        for f, path in earlier["unknown"]:
            plan["refused"].append((f, path, "the earlier repair made this frame here, and it is now neither as "
                                    "that repair made it nor as captured"))
        parts: dict[int, list[dict]] = {}
        captured: dict[int, object] = {}
        for number, (item, accepted) in enumerate(selected, 1):
            # Only findings with a frame given a verdict to repair are made
            # again; each such verdict must be on an entry the finding has now.
            progress.update(f"{label}; finding {number}/{len(selected)} at {item['time']}")
            try:
                frames, from_frames, from_field, first, n, _ = P.repaired_frames(item)
            except P.FramesUnread as exc:
                plan["refused"].append((None, item["key"], str(exc)))
                continue
            entries = P.frames_of(item)
            for k in sorted(accepted - {e["key"] for e in entries}):
                plan["refused"].append((frame_of_key(k), item["key"], f"your verdict on the entry {k!r} is on a "
                                        "preview the finding no longer has -- its frames are drawn otherwise now: "
                                        "build the previews again and look at it"))
            for entry in entries:
                given = (reviews.get(entry["key"]) or {}) if entry["key"] in built else {}
                verdict = given.get("verdict") or ""
                if verdict not in VERDICT_HOW:
                    continue
                f = entry["shown"]
                if P.verdict_on(reviews, entry) != verdict:
                    plan["refused"].append((f, item["key"], "its fill is no longer the one your verdict was "
                                            "given on: build the previews again and look at it"))
                    continue
                if f in protected and f not in again:
                    if (f, protected[f]) not in plan["kept"]:
                        plan["kept"].append((f, protected[f]))
                    continue
                if f in protected and (f, protected[f]) not in plan["again"]:
                    plan["again"].append((f, protected[f]))
                k = f - first
                rgb = from_frames[k] if verdict == "frames" else from_field[k]
                rows = set(np.flatnonzero(np.any(rgb != frames[k], axis=(1, 2))).tolist())
                apart = still_apart(previews, entry, verdict, rgb, rows)
                if apart > STILL_MATCH:
                    plan["refused"].append((f, item["key"], f"the repair made now is {apart} levels from the "
                                            "preview you judged: build the previews again and look at it"))
                    continue
                captured[f] = frames[k]
                parts.setdefault(f, []).append({"finding": item["key"], "key": entry["key"], "verdict": verdict,
                                                "fill_id": entry["fill_id"], "time": item["time"],
                                                "rows": rows, "rgb": rgb, "apart": apart})
        for f in sorted(parts):
            rgb, rows, overlap = merge_parts(captured[f], parts[f])
            plan["frames"].append({"frame": f, "parts": parts[f], "rows": rows, "overlap": overlap,
                                   "rgb": rgb, "captured": captured[f]})
        plan["kept"].sort()
        plan["again"] = sorted(x for x in plan["again"] if x[0] in parts)
        planned = [[fr["frame"], sorted([p["key"], p["verdict"], p["fill_id"]] for p in fr["parts"])]
                   for fr in plan["frames"]]
        plan["digest"] = sha(json.dumps([__version__, plan["dv"], planned]
                                        + ([[f for f, _ in plan["again"]]] if plan["again"] else [])).encode())
        out[tape] = plan
        progress.update(f"finished {label}")
        log(f"   Checked: {len(plan['frames'])} frame(s) to repair, {len(plan['refused'])} refusal(s).")
    return out


def how_of(frame_plan: dict) -> str:
    hows = sorted({VERDICT_HOW[p["verdict"]] for p in frame_plan["parts"]})
    text = " and ".join(hows)
    if len(frame_plan["parts"]) > 1:
        text += f"; {len(frame_plan['parts'])} findings" + (
            f", their mean on rows {spans(frame_plan['overlap'])}" if frame_plan["overlap"] else "")
    return text


def plan_status(plan: dict) -> str:
    if plan["refused"]:
        return "BLOCKED"
    return "READY" if plan["frames"] else "NO CHANGES"


def plan_notices(plan: dict) -> list[str]:
    lines = []
    combined = [fr for fr in plan["frames"] if len(fr["parts"]) > 1]
    if combined:
        when = ", ".join(f"{at(fr['frame'])} (frame {fr['frame']})" for fr in combined)
        lines += [f"   Review combined repairs: {when}.",
                  "   These frames combine findings you reviewed separately. After the run, the review it",
                  "   prints (review_repairs.py) lists them first; look at them before copying the DV back."]
    target = os.path.join(os.path.dirname(plan["dv"]), plan["out"])
    if plan["frames"] and os.path.exists(target):
        kind = "the source capture itself" if os.path.realpath(target) == os.path.realpath(plan["dv"]) \
            else "an existing repaired file"
        lines.append(f"   Copying back will replace {kind}: {target}")
        lines.append("   Keep the new artifacts folder beside the DV so these repairs can be undone.")
    for f, finding, why in plan["refused"]:
        moment = f"{at(f)} (frame {f})" if f is not None else finding
        lines.append(f"   REFUSED {moment}: {why}")
    if plan["kept"]:
        lines.append(f"   {len({f for f, _ in plan['kept']})} frame(s) given a repair verdict are already repaired, "
                     f"and left as they are: {moments({f for f, _ in plan['kept']}, 12)}.")
        lines.append("   New damage in another part of one: name it with --repair-again N (a session's plan "
                     "and run) to repair it on top.")
    if plan.get("again"):
        lines.append(f"   Repaired again, on top of an earlier repair: {moments({f for f, _ in plan['again']})}.")
    missing = set(plan.get("asked_again", ())) - {f for f, _ in plan.get("again", [])}
    if missing:
        lines.append(f"   Named with --repair-again, but no preview of it accepted, so not repaired again: "
                     f"{moments(missing)}. Build the previews with the same --repair-again, judge it, and plan "
                     "again.")
    return lines


def describe(tape: str, plan: dict, details: bool = False) -> list[str]:
    lines = [f"== {tape}: {len(plan['frames'])} frame(s) to repair; {plan_status(plan)}",
             f"   {os.path.basename(plan['dv'])} -> {plan['out']}"]
    lines.extend(plan_notices(plan))
    if not details:
        return lines
    for fr in plan["frames"]:
        times = ", ".join(sorted({p["time"] for p in fr["parts"]}))
        lines.append(f"   f{fr['frame']}  {at(fr['frame'])}  {how_of(fr)}  rows {spans(fr['rows'])}"
                     f"  (finding {times}; {max(p['apart'] for p in fr['parts'])} levels from the still)")
    for f, record in plan["kept"]:
        lines.append(f"   kept f{f}: already repaired in this capture ({record})")
    for f, record in plan.get("again", []):
        lines.append(f"   again f{f}: repaired on top of {record}")
    for record in plan["supersedes"]:
        lines.append(f"   supersedes the earlier repair {record}: its frames are repaired again from the capture")
    if not plan["frames"]:
        lines.append("   nothing to repair")
    return lines


# ---------------------------------------------------------------- one tape

class Tape:
    """A tape's work folder: its state, the copy, the artifacts."""

    def __init__(self, work: str, tape: str, plan: dict | None = None):
        self.dir = os.path.join(work, tape)
        self.tape = tape
        self.state = {}
        with contextlib.suppress(OSError, ValueError):
            with open(os.path.join(self.dir, STATE), encoding="utf-8") as fh:
                self.state = json.load(fh)
        self.plan = plan

    def save(self, **change) -> None:
        self.state.update(change)
        os.makedirs(self.dir, exist_ok=True)
        write_json(os.path.join(self.dir, STATE), self.state)

    @property
    def stage(self) -> str:
        return self.state.get("stage", "")

    def reached(self, stage: str) -> bool:
        return self.stage in STAGES and STAGES.index(self.stage) >= STAGES.index(stage)

    @property
    def copy(self) -> str:
        return os.path.join(self.dir, self.state["out"])

    @property
    def artifacts(self) -> str:
        return os.path.join(self.dir, self.state["artifacts"])


def source_identity(path: str) -> dict:
    st = os.stat(path)
    return {"path": path, "size": st.st_size, "mtime_ns": st.st_mtime_ns, "inode": st.st_ino}


def copy_capture(t: Tape, log=say) -> None:
    """The capture copied into the work folder, the SHA-256 of every frame
    and of the whole kept as it is read. A plan with "input_sha256" (a
    session's) takes the copy only if it is that file: otherwise nothing is
    kept, and the tape refused."""
    src = t.plan["dv"]
    size = os.path.getsize(src)
    if size % FRAME_BYTES:
        raise Refused(f"{src}: {size} bytes, not a whole number of NTSC DV frames")
    os.makedirs(t.dir, exist_ok=True)
    free = shutil.disk_usage(t.dir).free
    if free < size + 2 ** 30:
        raise Refused(f"{t.dir}: {free / 2 ** 30:.1f} GiB free, {size / 2 ** 30:.1f} GiB needed and 1 more")
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    artifacts = f"{os.path.basename(src)}-repair_{stamp}"
    out = t.plan["out"]
    os.makedirs(os.path.join(t.dir, artifacts), exist_ok=True)
    partial = os.path.join(t.dir, out + ".partial")
    total = size // FRAME_BYTES
    hashes, whole = [], hashlib.sha256()
    log(f"   copying {src} ({size / 2 ** 30:.1f} GiB)")
    step = max(1, total // 10)
    with open(src, "rb") as fh, open(partial, "wb") as dst:
        for n in range(total):
            data = fh.read(FRAME_BYTES)
            if len(data) != FRAME_BYTES:
                raise RuntimeError(f"{src}: frame {n} could not be read whole")
            dst.write(data)
            whole.update(data)
            hashes.append(sha(data))
            if n and n % step == 0:
                log(f"   copied {100 * n // total}%")
        dst.flush()
        os.fsync(dst.fileno())
    expected = t.plan.get("input_sha256")
    if expected and whole.hexdigest() != expected:
        os.remove(partial)
        shutil.rmtree(os.path.join(t.dir, artifacts))
        raise Refused(f"{src} is not the file the session began with: its SHA-256 is {whole.hexdigest()} now, "
                      f"{expected} then. Nothing was repaired. Start a new session on it.")
    os.replace(partial, os.path.join(t.dir, out))
    write_manifest(os.path.join(t.dir, artifacts, MANIFEST), hashes)
    st = os.stat(src)
    os.utime(os.path.join(t.dir, out), ns=(st.st_atime_ns, st.st_mtime_ns))
    t.save(tape=t.tape, stage="copied", source=source_identity(src), source_sha256=whole.hexdigest(),
           frames_total=total, out=out, artifacts=artifacts, plan_digest=t.plan["digest"],
           copied_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))


def render_frame(t: Tape, fr: dict) -> dict:
    """One repaired frame made and kept: the frame as captured, the frame
    repaired, and a still of the two. Its record."""
    f = fr["frame"]
    original = read_frame(t.plan["dv"], f)
    check_layout(original)
    if sha(original) != read_manifest_hash(t, f):
        raise RuntimeError(f"frame {f} of the capture is not the frame copied")
    planes = decode_yuv(original)
    target = rgb_to_yuv(fr["rgb"])
    rows = sorted(fr["rows"])
    merged = [p.copy() for p in planes]
    for c in range(3):
        merged[c][rows] = target[c][rows]
    repaired, taken = splice(original, encode_dv(planes), encode_dv(merged))
    if not same_but_video(original, repaired):
        raise RuntimeError(f"frame {f}: a block other than video, or a block id, would change")
    got = decode_yuv(repaired)
    others = [y for y in range(H) if y not in fr["rows"]]
    name = f"f{f:07d}.dv"
    for sub, data in (("original", original), ("repaired", repaired)):
        os.makedirs(os.path.join(t.artifacts, sub), exist_ok=True)
        write_bytes(os.path.join(t.artifacts, sub, name), data)
    write_still(os.path.join(t.artifacts, "stills", f"f{f:07d}.jpg"), f, original, repaired, rows, how_of(fr))
    return {"frame": f, "time": at(f), "how": how_of(fr),
            "findings": [{"finding": p["finding"], "entry": p["key"], "verdict": p["verdict"],
                          "fill_id": p["fill_id"], "still_apart": p["apart"]} for p in fr["parts"]],
            "rows": runs_of(fr["rows"]), "rows_of_more_than_one": runs_of(fr["overlap"]),
            "segments_replaced": len(taken), "segments_kept": len(VIDEO_OFFSETS) // SEGMENT - len(taken),
            "psnr_rows_filled_db": psnr(got[0][rows], merged[0][rows]),
            "psnr_elsewhere_db": psnr(got[0][others], planes[0][others]),
            "original": f"original/{name}", "repaired": f"repaired/{name}", "still": f"stills/f{f:07d}.jpg",
            "original_sha256": sha(original), "repaired_sha256": sha(repaired),
            "plan_part": sha(json.dumps(sorted([p["key"], p["verdict"], p["fill_id"]]
                                               for p in fr["parts"])).encode())}


_MANIFESTS: dict[str, list[str]] = {}


def read_manifest_hash(t: Tape, frame: int) -> str:
    path = os.path.join(t.artifacts, MANIFEST)
    if path not in _MANIFESTS:
        _MANIFESTS[path] = read_manifest(path)
    return _MANIFESTS[path][frame]


def write_still(path: str, frame: int, original: bytes, repaired: bytes, rows: list[int], how: str) -> None:
    """The frame as captured beside the frame repaired, each decoded from
    its DV, at full size, the rows filled marked beside each."""
    from PIL import Image, ImageDraw
    pictures = decode_rgb([original, repaired])
    side = P.MARK_MARGIN + W + P.MARK_MARGIN
    img = Image.new("RGB", (2 * side + cu.PAIR_GAP, cu.LABEL_BAND + H), (40, 40, 40))
    draw = ImageDraw.Draw(img)
    for j, (pic, text) in enumerate(zip(pictures, (f"AS CAPTURED  f{frame}  {at(frame)}",
                                                   f"REPAIRED  f{frame}  {how}"))):
        x0 = j * (side + cu.PAIR_GAP)
        img.paste(Image.fromarray(pic), (x0 + P.MARK_MARGIN, cu.LABEL_BAND))
        for edge in (x0, x0 + P.MARK_MARGIN + W):
            for a, b in runs_of(rows):
                draw.rectangle((edge + 2, cu.LABEL_BAND + a, edge + P.MARK_MARGIN - 3, cu.LABEL_BAND + b), fill=(255, 0, 0))
        P.fitted(draw, (x0 + P.MARK_MARGIN, 5), text, 18, W + P.MARK_MARGIN)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.save(path + ".tmp.jpg", quality=93)
    os.replace(path + ".tmp.jpg", path)


def render(t: Tape, log=say) -> None:
    """Each repaired frame made, those made already (a run stopped) kept."""
    done_path = os.path.join(t.artifacts, FRAMES_DONE)
    done = {}
    with contextlib.suppress(OSError, ValueError):
        with open(done_path, encoding="utf-8") as fh:
            done = {int(k): v for k, v in json.load(fh).items()}
    planned = {fr["frame"] for fr in t.plan["frames"]}
    for n, fr in enumerate(t.plan["frames"], 1):
        f = fr["frame"]
        part = sha(json.dumps(sorted([p["key"], p["verdict"], p["fill_id"]] for p in fr["parts"])).encode())
        rec = done.get(f)
        if rec and rec.get("plan_part") == part and all(
                os.path.isfile(os.path.join(t.artifacts, rec[k])) for k in ("original", "repaired", "still")):
            continue
        rec = render_frame(t, fr)
        done[f] = rec
        done = {k: v for k, v in done.items() if k in planned}
        write_json(done_path, {str(k): v for k, v in sorted(done.items())})
        filled = rec["psnr_rows_filled_db"]
        low = f" -- BELOW {LOW_PSNR:.0f} dB" if filled is not None and filled < LOW_PSNR else ""
        log(f"   [{n}/{len(t.plan['frames'])}] f{f} {at(f)}: {rec['how']}, rows {spans(fr['rows'])}; "
            f"{rec['segments_replaced']} of {len(VIDEO_OFFSETS) // SEGMENT} video segments replaced; "
            f"{rec['psnr_rows_filled_db']} dB on the rows filled{low}, {rec['psnr_elsewhere_db']} dB elsewhere")
    done = {k: v for k, v in done.items() if k in planned}
    write_json(done_path, {str(k): v for k, v in sorted(done.items())})
    t.save(stage="rendered", rendered_frames=sorted(done))


def frames_done(t: Tape) -> dict[int, dict]:
    with open(os.path.join(t.artifacts, FRAMES_DONE), encoding="utf-8") as fh:
        return {int(k): v for k, v in json.load(fh).items()}


def write_repairs(t: Tape, log=say) -> None:
    """The repaired frames written into the copy, in place -- each written
    again on a run taken up, the same bytes."""
    done = frames_done(t)
    with open(t.copy, "r+b") as fh:
        for f in sorted(done):
            with open(os.path.join(t.artifacts, done[f]["repaired"]), "rb") as rf:
                data = rf.read()
            if sha(data) != done[f]["repaired_sha256"]:
                raise RuntimeError(f"the repaired frame {f} kept is not the one made")
            fh.seek(f * FRAME_BYTES)
            fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    st = t.state["source"]
    os.utime(t.copy, ns=(os.stat(t.copy).st_atime_ns, st["mtime_ns"]))
    log(f"   wrote {len(done)} repaired frame(s) into {t.copy}")
    t.save(stage="written", written_frames=sorted(done))


def check_file(path: str, source: list[str], frames: dict[int, dict], log=say, what: str = "") -> dict:
    """Every frame of a repaired file against the capture's (`source`, its
    frames' SHA-256) and the repairs (`frames`): {"frames", "unchanged",
    "repaired", "backed_out", "differ": [frame numbers], "sha256": the
    whole file's}."""
    if os.path.getsize(path) != len(source) * FRAME_BYTES:
        return {"frames": os.path.getsize(path) // FRAME_BYTES, "unchanged": 0, "repaired": 0, "backed_out": [],
                "differ": ["the file is not the capture's size"], "sha256": ""}
    whole = hashlib.sha256()
    got = frame_hashes(path, log, what, whole)
    out = {"frames": len(got), "unchanged": 0, "repaired": 0, "backed_out": [], "differ": [],
           "sha256": whole.hexdigest()}
    for f, h in enumerate(got):
        rec = frames.get(f)
        if rec is None:
            if h == source[f]:
                out["unchanged"] += 1
            else:
                out["differ"].append(f)
        elif h == rec["repaired_sha256"]:
            out["repaired"] += 1
        elif h == rec["original_sha256"]:
            out["backed_out"].append(f)
        else:
            out["differ"].append(f)
    return out


def verify_copy(t: Tape, log=say) -> None:
    """Every frame of the copy read again: those not repaired the capture's,
    the repaired ones as made, each with the capture's own blocks but its
    video. The record and README written."""
    done = frames_done(t)
    source = read_manifest(os.path.join(t.artifacts, MANIFEST))
    result = check_file(t.copy, source, done, log, "checking every frame")
    if result["differ"] or result["backed_out"] or result["repaired"] != len(done):
        raise RuntimeError(f"{t.copy}: not as repaired -- {len(result['differ'])} frame(s) differ"
                           f" (first {result['differ'][:10]}); {len(result['backed_out'])} not repaired")
    for f, rec in done.items():
        if not same_but_video(read_frame(os.path.join(t.artifacts, rec["original"]), 0),
                              read_frame(t.copy, f)):
            raise RuntimeError(f"frame {f}: a block other than video, or a block id, differs from the capture's")
    whole = hashlib.sha256()
    with open(t.copy, "rb") as fh:
        for chunk in iter(lambda: fh.read(64 * FRAME_BYTES), b""):
            whole.update(chunk)
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    record = {
        "version": 2,
        "tool": f"apply_repairs.py {__version__}",
        "repaired_at": now,
        "mode": "video segments of each frame repaired, each with the frame's own DIF block ids; header, "
                "subcode, VAUX and audio blocks the capture's",
        "frame_bytes": FRAME_BYTES,
        "source": dict(t.state["source"], sha256=t.state["source_sha256"], frames=t.state["frames_total"]),
        "output": {"name": t.state["out"], "sha256": whole.hexdigest(), "size": os.path.getsize(t.copy)},
        "source_frames_sha256": MANIFEST,
        "previews": t.state.get("previews", ""),
        "supersedes": t.plan["supersedes"] if t.plan else t.state.get("supersedes", []),
        "follows": made_by(t.state["source"]["path"], t.state["source_sha256"]),
        "kept": [[f, r] for f, r in (t.plan["kept"] if t.plan else [])],
        "repaired_again": [[f, r] for f, r in (t.plan.get("again", []) if t.plan else [])],
        "frames": [done[f] for f in sorted(done)],
        "verified": {"at": now, "frames": result["frames"], "unchanged": result["unchanged"],
                     "repaired": result["repaired"]},
    }
    write_json(os.path.join(t.artifacts, RECORD), record)
    write_readme(t, record)
    t.save(stage="verified", verified_at=now, output_sha256=record["output"]["sha256"])
    log(f"   verified: {result['unchanged']} frames the capture's own, {result['repaired']} repaired as made")


def write_readme(t: Tape, record: dict) -> None:
    me = os.path.relpath(os.path.abspath(__file__))
    # Run from the folder's parent so these paths survive a move to another drive.
    dv, folder = record["output"]["name"], os.path.basename(t.artifacts)
    settings = ["archive=/path/to/current/archive"]
    steps = []
    replaced = os.path.basename(record["source"]["path"]) == dv
    if replaced:
        # backout logs into the record it is given, so the folder is copied
        # too: the archive is only read, and its record names no scratch file.
        settings.append("scratch=/path/to/scratch")
        steps = [f"cp \"$archive\"/{q(dv)} \"$scratch\"/input.dv",
                 f"cp -r \"$archive\"/{q(folder)} \"$scratch\"/",
                 f"python3 {q(me)} backout --dv \"$scratch\"/input.dv --record \"$scratch\"/{q(folder)}",
                 "original=\"$scratch\"/input.dv"]
    # Chained: pasted into a shell, a failed copy or backout must stop there.
    # Run on, the comparison would show the repaired DV on both sides.
    comparison = settings + [f"{step} &&" for step in steps] + [
        comparison_command(t, record["frames"], archived=True)]
    recreate = ("Copy-back replaced this run's input with the repaired DV, so the input is recreated first: "
                "set `scratch` to a directory with room for one more copy of the DV. The lines below copy "
                "the repaired DV and this folder there and undo every repair on the copies; the archive is "
                "only read, and the tool confirms the copy is this run's input, byte for byte. A failed step "
                "stops the rest, the comparison included. If you kept a full copy of the input, set "
                "`original` to it instead and run only the last line.") if replaced else \
        "The working DV is not needed."
    lines = [f"# Repairs of {os.path.basename(record['source']['path'])}", "",
             f"{len(record['frames'])} frames repaired in `{record['output']['name']}`.", "",
             "## Compare the repairs", "",
             "Open the linked stills below: **original on the left, repaired on the right**. They are decoded "
             "from the saved DV frames, including the final DV encoding. Red marks beside each picture show "
             "the repaired rows. View at full size; check that the damage is gone without smearing or "
             "duplicating moving edges. Inspect every changed frame, especially those marked **combined**.", "",
             "After copying back, use synchronized playback from the repository root. Set `archive` to "
             "the current directory holding the repaired DV" + ("" if replaced else " and its input capture")
             + f". {recreate}", "",
             "```bash", *comparison, "```", "", "Space pauses both videos; comma/period steps both; `t` toggles half speed; `q` quits. "
             "Use `--start` to visit the times below. Both files have the same timeline; no alignment is needed.", "",
             "| DV time | Frame | Before / after | Repair | Review |",
             "|---|---|---|---|---|"]
    for f in record["frames"]:
        combined = "**combined**" if len(f["findings"]) > 1 else ""
        lines.append(f"| {f['time']} | {f['frame']} | [compare]({f['still']}) | {f['how']} | {combined} |")
    lines += ["", "## Keep these files for rollback", "",
              "Copy this **entire folder** beside the repaired DV and retain it with your archive:", "",
              "- `original/`: every changed frame as captured, byte for byte (the rollback data).",
              "- `repaired/`: the replacement DV frames.",
              "- `stills/`: the original and repaired pictures side by side.",
              "- `repair_record.json` and `source_frames.sha256.gz`: frame locations and checksums.", "",
              "The original full capture, previews, and working `state.json` are not needed for rollback. "
              "The repaired DV and this folder can move to another drive together.", "",
              "## Verify or undo later", "",
              "From the repository root, set the archive directory to wherever the DV and this folder "
              "are kept now:", "", "```bash", "archive=/path/to/current/archive",
              f"python3 {q(me)} verify --dv \"$archive\"/{q(dv)} --record \"$archive\"/{q(folder)}",
              "```", "", "To undo, mount that drive writable first. **This changes the specified DV in place.** "
              "Keep a separate copy first if you want to retain the repaired version.", "", "```bash",
              f"python3 {q(me)} backout --dv \"$archive\"/{q(dv)} --record \"$archive\"/{q(folder)}",
              "```", "", "Without `--frame`, all repairs in this record are undone. Add `--frame N` "
              "(repeatable) to undo selected frames. Return the archive drive to read-only afterwards.", "",
              "The tool restores the saved original frames at their recorded positions and checks every "
              "frame against the original checksums. Undoing all repairs restores the **input to this run**, "
              "byte for byte. " + (
                  f"That input is the output of the earlier repair in `{record['follows']}`: this repair is "
                  "layered on it. Undo this one first, then that one with its own folder." if record.get("follows")
                  else "If that input was already repaired, undo older runs in reverse order using their own "
                  "retained folders."),
              "", "`verify` passes frames as repaired or as they were before this run, and counts those backed "
              "out; `apply_repairs.py archive-check --dv DV --record FOLDER` passes only the exact file this "
              "run made, as the newest repair of that DV.",
              "", "## Without the repository", "",
              "`dv_repair_view.py` shows these repairs, as captured beside repaired, and "
              "`dv_repair_toggle.py` switches the DV between its repairs and its frames as captured, and "
              "checks it. Both read only this folder and the DV beside it, so copies kept with the captures "
              "work without the repository: `python3 dv_repair_view.py`, or `python3 dv_repair_toggle.py "
              "status`, in the folder that holds them. The repository's `dv/REPAIR.md` says how to keep "
              "those copies current.",
              "", "<details>", "<summary>Technical record</summary>", "",
              f"Made {record['repaired_at']} by {record['tool']}. Only video changed; audio and metadata "
              "retain their captured bytes. Every unchanged frame was verified byte for byte.", "",
              f"Input SHA-256: `{record['source']['sha256']}`. Per-frame rows, video segments, and encoding "
              "measurements are in `repair_record.json`.", "", "</details>"]
    with open(os.path.join(t.artifacts, "README.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def back_on_drive(t: Tape, to: str | None, log=say) -> bool:
    """Whether the repaired copy and its artifacts are back beside the
    capture (or in `to`) as made: then the work folder's copy and its
    artifacts folder are deleted, the ones there the only ones needed.
    Said, either way."""
    there = to or os.path.dirname(t.state["source"]["path"])
    dv = os.path.join(there, t.state["out"])
    folder = os.path.join(there, t.state["artifacts"])
    if not os.path.isfile(dv) or not os.path.isdir(folder):
        log(f"== {t.tape}: repaired and verified, waiting to be copied back to {there}")
        return False
    unlike = artifacts_unlike(t.artifacts, folder)
    if unlike:
        log(f"== {t.tape}: the artifacts folder {folder} is not this repair's, whole -- {len(unlike)} file(s) "
            f"missing or different (first {unlike[:5]}): copy the artifacts folder back again")
        return False
    log(f"== {t.tape}: checking the copy at {dv}")
    result = check_file(dv, read_manifest(os.path.join(t.artifacts, MANIFEST)), frames_done(t), log,
                        "checking every frame")
    if result["differ"] or result["backed_out"]:
        log(f"   {dv} is not the repaired file ({len(result['differ'])} frame(s) differ, "
            f"{len(result['backed_out'])} as captured): copy it back again")
        return False
    # Returned is kept first: a run stopped while deleting finishes the deleting next time.
    t.save(stage="returned", returned_to=there, returned_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    clean_up(t)
    log(f"   the same, frame for frame and file for file: the work folder's copy and sidecar folder deleted ({t.dir})")
    return True


def capture_rewritten(t: Tape, to: str | None) -> bool:
    """Whether the repaired copy goes back over its capture (a capture named
    for an earlier repair) and the capture is no longer known to be the one
    its verdicts were given on -- its identity (bf.capture_digest) not the
    one the fills of the repair's verdicts name, or not to be had: written
    since, by the copy back or otherwise, or not to be read. A plan made
    again from it would take none of them."""
    src = t.state["source"]["path"]
    there = to or os.path.dirname(src)
    if os.path.realpath(os.path.join(there, t.state["out"])) != os.path.realpath(src):
        return False
    now = P.bf.capture_digest(src)
    fills = [p["fill_id"] for rec in frames_done(t).values() for p in rec["findings"]]
    return any(" capture " in f for f in fills) and not (now and any(f.endswith(f" capture {now}") for f in fills))


def capture_as_captured(t: Tape, log=say) -> bool:
    """Whether the capture is, every frame, as it was copied (the frames'
    SHA-256 kept with the copy): whole, and no frame of a repair in it."""
    src = t.state["source"]["path"]
    source = read_manifest(os.path.join(t.artifacts, MANIFEST))
    try:
        return os.path.getsize(src) == len(source) * FRAME_BYTES and \
            frame_hashes(src, log, "checking every frame of the capture") == source
    except OSError:
        return False


def repair_there(t: Tape) -> bool:
    """Whether a frame the repair changed is, in the capture, as repaired:
    the repair copied over it, not backed out."""
    try:
        return any(rec["repaired_sha256"] != rec["original_sha256"]
                   and sha(read_frame(t.state["source"]["path"], f)) == rec["repaired_sha256"]
                   for f, rec in frames_done(t).items())
    except (OSError, RuntimeError):
        return False


def verdicts_changed(t: Tape, previews: str) -> list[str]:
    """The tape's entries whose verdict now -- on an entry the previews hold
    as last built -- is not the one the repair was made on, each said as
    made and now: none while every verdict holds. Read from the record and
    the previews alone, nothing made again; an entry on a frame an earlier
    repair keeps is not this repair's."""
    _, reviews = previews_read(previews)
    with open(os.path.join(previews, "items.json"), encoding="utf-8") as fh:
        shown = {i["key"]: i["shown"] for i in json.load(fh) if i.get("tape") == t.tape}
    with open(os.path.join(t.artifacts, RECORD), encoding="utf-8") as fh:
        kept = {f for f, _ in json.load(fh).get("kept", [])}
    made = {p["entry"]: (p["verdict"], p["fill_id"]) for rec in frames_done(t).values() for p in rec["findings"]}
    now = {k: (r["verdict"], r.get("fill") or "") for k, r in reviews.items()
           if k in shown and shown[k] not in kept and r.get("verdict") in VERDICT_HOW}
    out = []
    for k in sorted(made.keys() | now.keys()):
        was, is_ = made.get(k), now.get(k)
        if was == is_:
            continue
        line = f"   {k}: repaired {VERDICT_HOW[was[0]]}" if was else f"   {k}: not repaired"
        line += f", now {VERDICT_HOW[is_[0]]}" if is_ else ", now no verdict to repair"
        out.append(line + (" (given on another preview)" if was and is_ and was[0] == is_[0] else ""))
    return out


def planned_again_over_capture(t: Tape, to: str | None, changed: list[str], log=say) -> bool:
    """With verdicts changed (`changed`) since the repair was made, whether
    the capture it goes back over, written since, may be planned again
    from: only as captured, every frame -- a plan may drop the work folder,
    then the only copy of the repair and of the frames as captured. Refused
    otherwise, said with what to do: the repair in it, its verdicts given
    back or the repair backed out; one neither (a copy back stopped part
    way, or no capture there), the repair copied back whole first."""
    src = t.state["source"]["path"]
    there = to or os.path.dirname(src)
    if not os.path.isdir(there):
        log(f"[ERROR] {t.tape}: {there}, the capture's folder, is not there -- its drive not mounted? Mount it and "
            f"run this again. Nothing is dropped from the work folder ({t.dir}).")
        return False
    record = os.path.join(there, t.state["artifacts"])
    # The archive's record only whole: backout needs its frames as captured.
    record = record if os.path.isdir(record) and not artifacts_unlike(t.artifacts, record) else t.artifacts
    backout = "   " + shlex.join(["python3", os.path.relpath(os.path.abspath(__file__)), "backout",
                                  "--dv", src, "--record", record])
    if repair_there(t):
        log(f"[ERROR] {t.tape}: the repair is in {src} already, over its capture, but {len(changed)} verdict(s) are "
            "not those it was made on:")
        for line in changed:
            log(line)
        log("   Give those verdicts back as they were to take the repair as it is; or, to repair the tape as "
            "they say now, back the repair out, build the previews again and look at them:")
        log(backout)
        return False
    if capture_as_captured(t, log):
        return True
    log(f"[ERROR] {t.tape}: {src}, the capture the repair goes back over, cannot be read as the repair or as "
        f"captured, every frame, and {len(changed)} verdict(s) are not those the repair was made on:")
    for line in changed:
        log(line)
    log(f"   Nothing is dropped from the work folder ({t.dir}). Copy the repair back whole; then give those "
        "verdicts back as they were, or back the repair out, build the previews again and look at them:")
    for line in remounted(there, [f"   cp --preserve=timestamps {q(t.copy)} {q(there)}/", backout]):
        log(line)
    return False


def clean_up(t: Tape) -> None:
    """A returned tape's copy and artifacts folder deleted from the work
    folder: what is left of them, after a run stopped part way through."""
    with contextlib.suppress(FileNotFoundError):
        os.remove(t.copy)
    if os.path.isdir(t.artifacts):
        shutil.rmtree(t.artifacts)


def artifacts_unlike(mine: str, there: str) -> list[str]:
    """The files of the artifacts folder `mine` (the work folder's) missing
    from `there`, or other there: none for a whole copy."""
    out = []
    for root, _, files in os.walk(mine):
        for name in sorted(files):
            rel = os.path.relpath(os.path.join(root, name), mine)
            other = os.path.join(there, rel)
            if not os.path.isfile(other) or not filecmp.cmp(os.path.join(mine, rel), other, shallow=False):
                out.append(rel)
    return sorted(out)


def comparison_command(t: Tape, frames: list[dict], *, archived: bool = False) -> str:
    """Compare the input and repair, either in the work folder or under $archive."""
    comparator = os.path.relpath(os.path.join(HERE, "../../../compare/dual_compare.sh"))
    first = min((f["frame"] for f in frames), default=30)
    command = shlex.join([comparator, "--aligned", "--start", at(max(0, first - 30)),
                          "--left-label", "As captured", "--right-label", "Repaired"])
    if archived:
        source = os.path.basename(t.state["source"]["path"])
        left = '"$original"' if source == t.state["out"] else '"$archive"/' + q(source)
        return command + " " + left + ' "$archive"/' + q(t.state["out"])
    return command + " " + shlex.join([t.state["source"]["path"], t.copy])


def options_given(work: str, findings: str | None, previews: str | None, to: str | None) -> list[str]:
    """Those of a run's options that are not the defaults -- the work
    folder, findings, previews and copy-back folder -- for a command printed
    to go on with the run to give them again."""
    out = []
    for flag, value, default in (("--work", work, DEFAULT_WORK), ("--findings", findings, DEFAULT_FINDINGS),
                                 ("--previews", previews, DEFAULT_PREVIEWS), ("--to", to, None)):
        if value and (default is None or os.path.abspath(value) != os.path.abspath(default)):
            out += [flag, value]
    return out


def run_options(t: Tape) -> list[str]:
    """The options the tape's own run was given, as options_given says them."""
    return options_given(os.path.dirname(t.dir), t.state.get("findings"), t.state.get("previews"), t.state.get("to"))


def archive_steps(t: Tape, number: int) -> list[str]:
    """Putting a verified repair in the archive, numbered from `number`: the
    DV and its whole artifacts folder copied back beside the capture (or to
    the run's --to), then the copy there verified by a run of this tape
    alone, given the run's own options (review_repairs.py says these too)."""
    there = t.state.get("to") or os.path.dirname(t.state["source"]["path"])
    command = ["python3", os.path.relpath(os.path.abspath(__file__)), "run", *run_options(t)]
    where = f"to {there}" if t.state.get("to") else "back beside the capture"
    copies = [f"   cp --preserve=timestamps {q(t.copy)} {q(there)}/",
              f"   cp -r --preserve=timestamps {q(t.artifacts)} {q(there)}/"]
    if not os.path.isdir(there):
        lines = [f"{number}. Copy BOTH {where} -- {there} is not there now: its drive not mounted? Mount it and ask "
                 "again for these steps, its drive's remounting with them if it is kept read-only:", *copies]
    elif read_only_drive(there):
        lines = [f"{number}. Copy BOTH {where} -- mount the drive read-write first:", *remounted(there, copies)]
    else:
        lines = [f"{number}. Copy BOTH {where}:", *copies]
    target = os.path.join(there, t.state["out"])
    if os.path.exists(target):
        if os.path.realpath(target) == os.path.realpath(t.state["source"]["path"]):
            lines.append(f"   ({t.state['out']} there is the capture itself: the copy replaces it; "
                         "backout with the artifacts puts it back)")
        else:
            lines.append(f"   ({target} already exists -- an earlier repair's: the copy replaces it)")
    return lines + ["", f"{number + 1}. Verify the archived copy:",
                    f"   {shlex.join(command + ['--tape', t.tape])}", "",
                    "   After verification succeeds, the working copy of the DV and its sidecar folder",
                    f"   are deleted from {t.dir}.", "",
                    "Then, to repair the next tape:", f"   {shlex.join(command)}"]


def copy_back_steps(t: Tape, session: dict | None = None) -> list[str]:
    if session:
        return session_steps(t, session)
    there = t.state.get("to") or os.path.dirname(t.state["source"]["path"])
    me = os.path.relpath(os.path.abspath(__file__))
    frames = list(frames_done(t).values())
    target = os.path.join(there, t.state["out"])
    lines = ["", f"Repaired and verified: {t.copy}", f"   with its artifacts: {t.artifacts}/", "",
             "1. Review before copying back -- each repaired place in turn, those to look at hardest listed first:",
             f"   python3 {q(os.path.relpath(os.path.join(HERE, 'review_repairs.py')))} {q(t.artifacts)}",
             "   Its stills enlarged, then as captured beside repaired at a fifth of full speed; q next, Q stop."]
    lines += ["", f"Original frame backups ({len(frames)} files): {os.path.join(t.artifacts, 'original')}/",
              "Keep the entire artifacts folder with the DV; it is required for future rollback.", ""]
    lines += archive_steps(t, 2)
    lines += ["", "Undo later, using the archived files (drive writable; changes that DV IN PLACE):",
              f"   python3 {q(me)} backout --dv {q(target)} --record {q(os.path.join(there, t.state['artifacts']))}",
              "   Add --frame N to undo just that frame; omit it to undo every repair from this run.",
              "   The saved original frames are restored, then every frame is checked against the capture's checksums."]
    return lines


def q(path: str) -> str:
    return shlex.quote(path)


def read_only_drive(folder: str) -> str | None:
    """The mount point of the drive holding `folder` when that drive is kept
    read-only -- mounted so now, or so in FSTAB: the one to remount
    read-write for a copy to it, and read-only again after. None for a
    folder not there (its drive not mounted: the folder above it, there, is
    on another drive -- the system's own) or on a drive kept writable."""
    if not os.path.isdir(folder):
        return None
    path = os.path.realpath(folder)
    while not os.path.ismount(path):
        path = os.path.dirname(path)
    if os.statvfs(path).f_flag & os.ST_RDONLY:
        return path
    try:
        with open(FSTAB, encoding="utf-8") as fh:
            mounts = [f for f in (line.split("#", 1)[0].split() for line in fh) if len(f) >= 4]
    except OSError:
        return None
    return path if any(f[1] == path and "ro" in f[3].split(",") for f in mounts) else None


def remounted(folder: str, steps: list[str]) -> list[str]:
    """`steps`, writing to `folder`, between its drive remounted read-write
    and read-only again -- as they are for a drive kept writable."""
    drive = read_only_drive(folder)
    if not drive:
        return steps
    return [f"   sudo mount -o remount,rw {drive}", *steps, f"   sudo mount -o remount,ro {drive}"]


# ---------------------------------------------------------------- commands

def run(findings: str, previews: str, work: str, tapes=None, to: str | None = None, keep_going: bool = False,
        log=say, session: dict | None = None, again=()) -> int:
    """Each tape in turn: planned, copied, its frames repaired and written,
    every frame verified -- then a stop, for it to be copied back (not with
    `keep_going`). A run takes up each tape where the last left off; a tape
    copied back is checked and its copy freed before the next is begun. A
    session's run (`session`, its session.json; `again`, plan_tapes') is
    its tape alone, and its copy back is checked by `session return`."""
    os.makedirs(work, exist_ok=True)
    previews_read(previews)               # before anything: unreadable, it would read as no verdicts
    every = sorted({i["tape"] for i in P.prepared(findings, previews, again)[0]})
    names = every
    if tapes:
        unknown = sorted(set(tapes) - set(every))
        if unknown:
            log(f"[ERROR] no previews for {', '.join(unknown)}")
            return 2
        names = [n for n in every if n in tapes]
    for name in names:
        t = Tape(work, name)
        if t.stage == "returned":
            if os.path.exists(t.copy) or os.path.isdir(t.artifacts):
                clean_up(t)
                log(f"== {name}: returned; the rest of its copy and sidecar folder deleted from the work folder")
            continue
        stop = os.path.join(work, "STOP")
        if os.path.exists(stop):
            os.remove(stop)
            log(f"Stopped before {name}, as {stop} asked. Run again to go on.")
            return 0
        log(f"== {name}")
        # This run's options, kept with the tape for the commands it prints to
        # go on with it -- a verified tape's too, resumed here.
        options = {"previews": previews, "findings": os.path.abspath(os.path.expanduser(findings)),
                   "to": to and os.path.abspath(os.path.expanduser(to))}
        # A verified tape whose capture it goes back over has been written
        # since is checked there without a plan, while the verdicts it was
        # made on hold: no plan takes them from that capture. With verdicts
        # changed, it is planned again only from the capture as captured.
        rewritten = t.stage == "verified" and capture_rewritten(t, to)
        changed = verdicts_changed(t, previews) if rewritten else []
        if changed and not planned_again_over_capture(t, to, changed, log):
            return 1
        checking = rewritten and not changed
        if not checking:
            plan = plan_tapes(findings, previews, [name], log, session, again)[name]
            # A verified tape is only checked where it was copied back to: the
            # plan's notices -- what repairing it would do -- are not for it.
            checking = t.stage == "verified" and t.state.get("plan_digest") == plan["digest"] and not plan["refused"]
            if not checking:
                for line in describe(name, plan)[1:]:
                    log(line)
            if plan["refused"]:
                log(f"[ERROR] {name}: {len(plan['refused'])} frame(s) refused -- nothing done on this tape; build the "
                    "previews again and look at those, or take back their verdicts")
                return 1
        if checking:
            t.save(**options)
            if session:
                for line in copy_back_steps(t, session):
                    log(line)
                return 0
            if not back_on_drive(t, to, log) and not keep_going:
                for line in copy_back_steps(t):
                    log(line)
                return 0
            continue
        if t.stage and not plan["frames"]:
            # Begun, and nothing to repair on it any more: the copy, part
            # repaired perhaps, is dropped with all begun on it.
            shutil.rmtree(t.dir)
            log(f"   nothing to repair on it any more: the work begun on it is dropped ({t.dir})")
            continue
        if not plan["frames"]:
            continue
        t.plan = plan
        if t.stage and (source_identity(plan["dv"]) != t.state.get("source")
                        or plan.get("input_sha256", t.state.get("source_sha256")) != t.state.get("source_sha256")):
            log(f"   {plan['dv']} has changed since it was copied: copied again")
            t.state = {}
        if t.stage and t.state.get("plan_digest") != plan["digest"]:
            if os.path.isfile(os.path.join(t.artifacts, FRAMES_DONE)) and os.path.isfile(t.copy):
                restore_written(t, log)     # any made may have been written, a run stopped while writing
            log("   the frames to repair are not those this tape was begun with: begun again from the copy")
            t.save(stage="copied", plan_digest=plan["digest"])
            with contextlib.suppress(FileNotFoundError):
                os.remove(os.path.join(t.artifacts, FRAMES_DONE))
        if not t.reached("copied") or not os.path.isfile(t.copy):
            copy_capture(t, log)
        t.save(**options, supersedes=plan["supersedes"])
        if not t.reached("rendered"):
            render(t, log)
        if not t.reached("written"):
            write_repairs(t, log)
        if not t.reached("verified"):
            verify_copy(t, log)
        if not keep_going:
            for line in copy_back_steps(t, session):
                log(line)
            return 0
    if keep_going:
        log("Every tape is repaired; see status for those to copy back.")
        return 0
    others = [n for n in every if n not in names and Tape(work, n).stage != "returned"]
    if not others:
        log("Every tape is done.")
        return 0
    command = ["python3", os.path.relpath(os.path.abspath(__file__)), "run",
               *options_given(work, os.path.abspath(os.path.expanduser(findings)), previews,
                              to and os.path.abspath(os.path.expanduser(to)))]
    log(f"Done: {', '.join(names)}. To go on with the other tapes:")
    log(f"   {shlex.join(command)}")
    return 0


def restore_written(t: Tape, log=say) -> None:
    """Every frame made for the copy put back as captured, from the
    artifacts -- written or not, the same bytes either way: the copy the
    capture's again, for other repairs."""
    done = frames_done(t)
    with open(t.copy, "r+b") as fh:
        for f, rec in done.items():
            fh.seek(f * FRAME_BYTES)
            fh.write(read_frame(os.path.join(t.artifacts, rec["original"]), 0))
        fh.flush()
        os.fsync(fh.fileno())
    log(f"   {len(done)} frame(s) made before put back as captured")


def status(work: str, log=say) -> int:
    for path in sorted(glob.glob(os.path.join(glob.escape(work), "*", STATE))):
        t = Tape(work, os.path.basename(os.path.dirname(path)))
        log(f"{t.tape:58} {t.stage or 'begun'}" + (f"  ({len(t.state.get('written_frames', []))} frames)"
                                     if t.reached("written") else ""))
    return 0


def plan_command(findings: str, previews: str, tapes=None, log=say, details: bool = False,
                 session: dict | None = None, again=()) -> int:
    plans = plan_tapes(findings, previews, tapes, log, session, again)
    total = sum(len(p["frames"]) for p in plans.values())
    refused = sum(len(p["refused"]) for p in plans.values())
    blocked = sum(bool(p["refused"]) for p in plans.values())
    log(f"\nRepair plan: {total} frame(s) on {sum(bool(p['frames']) for p in plans.values())} tape(s).")
    log(f"Checks: {refused} refusal(s); {blocked} blocked tape(s). No captures changed.")
    log("Uses the repairs you accepted on the preview page; audio and timecode stay unchanged.")
    if plans:
        width = max(len("Tape"), *(len(tape) for tape in plans))
        log(f"\n{'Tape':<{width}}  {'Frames':>6}  Result")
        for tape, plan in plans.items():
            log(f"{tape:<{width}}  {len(plan['frames']):>6}  {plan_status(plan)}")
        log("The Frames column counts each frame once, even when several findings affect it.")
        log("READY means the preview checks passed; BLOCKED means that tape will not be started.")
    for tape, plan in plans.items():
        notices = plan_notices(plan)
        if notices:
            log(f"\n{tape}:")
            for line in notices:
                log(line)
    left = [e for e in P.decided_left_out(previews, tapes, ("repair",)) if not P.repaired_before(e)]
    if left:
        log(f"\nDecided repair, but not previewed, so not in this plan ({len(left)}):")
        for line in P.left_out_lines(left):
            log(f"   {line}")
        if any(not e.get("note") for e in left):
            log(f"   {P.LEFT_HAND_STEPS}")
    if details:
        log("\nFrame details (diagnostics):")
        log("f is the zero-based frame number; time is its position in the DV.")
        log("Rows are the picture lines changed. 'Levels from the still' checks agreement with")
        log(f"the accepted preview (limit {STILL_MATCH}); it is not a repair-quality score.")
        for tape, plan in plans.items():
            for line in describe(tape, plan, details=True):
                log(line)
    else:
        log("\nFor frame numbers, rows, and preview diagnostics, repeat this command with --details.")
    if refused:
        log("\nNext: rebuild the previews and review the refused frames again, or withdraw their")
        log("accepted verdicts. Then repeat this plan. Resolve the refusals before running.")
    elif total and session:
        command = ["python3", os.path.relpath(os.path.abspath(__file__)), "session", "run",
                   "--session", session["folder"], *[x for f in sorted(again) for x in ("--repair-again", str(f))]]
        log("\nNext: repair it:")
        log(f"   {shlex.join(command)}")
        log("Then review it with the review_repairs.py command it prints, and copy it back with the")
        log("copy_back.sh it writes into the session folder.")
    elif total:
        command = ["python3", os.path.relpath(os.path.abspath(__file__)), "run"]
        for flag, value, default in (("--findings", findings, DEFAULT_FINDINGS),
                                     ("--previews", previews, DEFAULT_PREVIEWS)):
            if value != default:
                command += [flag, value]
        for tape in tapes or []:
            command += ["--tape", tape]
        log("\nNext: repair one tape:")
        log(f"   {shlex.join(command)}")
        log("Then review it with the review_repairs.py command it prints, and follow the printed commands")
        log("to copy back both the DV and its artifacts folder. Run again to verify the copy and continue.")
    else:
        log("\nNothing to apply. Only previews accepted as good from neighbouring frames or the")
        log("other field are repaired. To accept repairs, open the preview page:")
        viewer = os.path.join(os.path.dirname(os.path.relpath(__file__)), "preview_repairs.py")
        log(f"   {shlex.join(['python3', viewer, 'serve', '--dir', previews])}")
    return 1 if refused else 0


# ---------------------------------------------------------------- the archive

def record_problems(layer: dict) -> list[str]:
    """What is missing from a layer's record folder, or other than its
    record says: for this tool's records, every frame as captured and as
    repaired, the capture's frame checksums and README.md. A record of
    dv_replace_frames.sh's keeps no frames to check."""
    if layer["version"] < 2:
        return []
    name = layer["name"]
    try:
        _, manifest, frames = load_record(layer["record"])
    except (OSError, ValueError, KeyError, TypeError) as exc:
        return [f"{name}: its record cannot be read ({exc})"]
    out = []
    if layer["total"] is not None and len(manifest) != int(layer["total"]):
        out.append(f"{name}: {MANIFEST} holds {len(manifest)} frames, not {layer['total']}")
    for f, fr in sorted(frames.items()):
        if f < len(manifest) and manifest[f] != fr["original_sha256"]:
            out.append(f"{name}: frame {f} as captured is not the frame {MANIFEST} has")
        for which in ("original", "repaired"):
            try:
                with open(os.path.join(layer["record"], fr[which]), "rb") as fh:
                    data = fh.read()
            except OSError:
                out.append(f"{name}: {fr[which]} is missing")
                continue
            if sha(data) != fr[which + "_sha256"]:
                out.append(f"{name}: {fr[which]} is not frame {f} {'as captured' if which == 'original' else 'as repaired'}")
    if not os.path.isfile(os.path.join(layer["record"], "README.md")):
        out.append(f"{name}: no README.md")
    return out


def check_archive(dv: str, record: str | None = None, log=say, unrepaired: bool = False) -> tuple[list[str], str, dict]:
    """A DV in the archive read whole: (the problems -- none when it is
    exactly the output of the newest record in its history, that record
    `record` when one is given (no record's, `unrepaired`), its state named
    so wherever later repairs of it are beside it (state_problem), and
    every record in that history whole --, its SHA-256, its layers)."""
    if not os.path.isfile(dv):
        return [f"{dv} is not there"], "", {}
    size = os.path.getsize(dv)
    if not size or size % FRAME_BYTES:
        return [f"{dv}: {size} bytes, not a whole number of NTSC DV frames"], "", {}
    log(f"Reading {dv} whole ({size / 2 ** 30:.1f} GiB, {size // FRAME_BYTES} frames)")
    sha256 = file_sha256(dv, log, "read")
    try:
        layers = layers_of(dv, sha256)
    except Refused as exc:
        return [str(exc)], sha256, {}
    for line in history_lines(dv, sha256, layers):
        log(line)
    chain, problems = layers["chain"], []
    if layers["start"] == "incomplete":
        problems.append(f"{dv}: its history is incomplete -- the record folder of a repair that made it is missing")
    problem = state_problem(dv, layers, record, unrepaired)
    if problem:
        problems.append(problem)
    for x in chain:
        problems += record_problems(x)
    return problems, sha256, layers


def archive_check(dv: str, record: str | None = None, log=say, unrepaired: bool = False) -> int:
    problems, _, layers = check_archive(dv, record, log, unrepaired)
    for p in problems:
        log(f"[ERROR] {p}")
    if problems:
        log(f"ARCHIVE CHECK FAILED: {len(problems)} problem(s).")
        return 1
    chain = layers["chain"]
    named = f" -- the state named; the later repairs beside it taken as backed out ({', '.join(layers['later'])})" \
        if layers["later"] else ""
    log(f"ARCHIVE CHECK OK: {dv} is exactly the output of {chain[0]['name']}, and the record folders of its "
        f"{len(chain)} layer(s) are whole{named}." if chain else
        f"ARCHIVE CHECK OK: no repair record made {dv}{named}; nothing else to check.")
    return 0


# ---------------------------------------------------------------- sessions

def session_paths(folder: str) -> tuple[str, str]:
    """A session's previews folder and work folder."""
    return os.path.join(folder, P.SESSION_PREVIEWS), os.path.join(folder, SESSION_WORK)


def load_session(folder: str) -> dict:
    folder = os.path.abspath(os.path.expanduser(folder))
    try:
        with open(os.path.join(folder, P.SESSION), encoding="utf-8") as fh:
            s = json.load(fh)
        if not all(isinstance(s.get(k), str) and s[k] for k in ("tape", "dv", "findings")) \
                or not isinstance(s.get("input"), dict) or not s["input"].get("sha256"):
            raise ValueError(f"its {P.SESSION} names no tape, DV, findings or input SHA-256")
    except (OSError, ValueError) as exc:
        raise Refused(f"{folder} is not a repair session ({exc})") from None
    s["folder"] = folder
    return s


def save_session(s: dict) -> None:
    write_json(os.path.join(s["folder"], P.SESSION), {k: v for k, v in s.items() if k != "folder"})


def session_tape(s: dict) -> Tape:
    return Tape(session_paths(s["folder"])[1], s["tape"])


def session_stage(s: dict) -> str:
    """"returned", or the stage its tape has reached, or "started"."""
    return "returned" if s.get("returned_at") else session_tape(s).stage or "started"


def input_changed(s: dict) -> str:
    """Why a session's DV is not the file it began with, said; "" while it
    is -- its size, modification and change times and inode the same."""
    try:
        now = P.input_identity(s["dv"])
    except OSError as exc:
        return f"{s['dv']} cannot be read ({exc.strerror})"
    differ = [k for k in now if now[k] != s["input"].get(k)]
    return f"{s['dv']} has changed since the session began ({', '.join(differ)})" if differ else ""


def session_layers(s: dict) -> dict:
    """The layers a session's DV had when it began, as layers_of says them."""
    return {"chain": s["layers"], "start": s["start"], "unread": s.get("unread", []),
            "inactive": [({"name": y["name"]}, y["why"]) for y in s["inactive"]], "later": s.get("later", []),
            "made_from_this": s.get("made_from_this", [])}


def session_start(tape: str, dv: str, findings: str, sessions: str, log=say, record: str | None = None,
                  unrepaired: bool = False) -> int:
    """A repair session for one tape, on the DV named: read whole, its
    layers found, refused where they cannot be told, where its findings are
    not of its history, or where it is not the state named -- `record`'s
    output, or no repair's (`unrepaired`) -- or, named nothing, has later
    repairs beside it (state_problem); its folder made, and what to do next
    said."""
    dv, findings = (os.path.abspath(os.path.expanduser(x)) for x in (dv, findings))
    sessions = os.path.abspath(os.path.expanduser(sessions))
    if not os.path.isfile(dv):
        log(f"[ERROR] {dv} is not a file")
        return 1
    size = os.path.getsize(dv)
    if not size or size % FRAME_BYTES:
        log(f"[ERROR] {dv}: {size} bytes, not a whole number of NTSC DV frames")
        return 1
    capture = bf.tape_capture(findings, tape)
    if not capture:
        log(f"[ERROR] no tape {tape} in the findings tree {findings} (no events.json naming its capture)")
        return 1
    stem = os.path.splitext(os.path.basename(dv))[0]
    if stem not in (tape, tape + "_repaired"):
        log(f"[ERROR] {dv} is not the DV of {tape}: its name is neither {tape}.dv nor {tape}_repaired.dv")
        return 1
    for path in sorted(glob.glob(os.path.join(glob.escape(sessions), "*", P.SESSION))):
        with contextlib.suppress(Refused):
            other = load_session(os.path.dirname(path))
            if os.path.realpath(other["dv"]) == os.path.realpath(dv) and session_stage(other) != "returned":
                log(f"[ERROR] {other['folder']} is a session on {dv} not yet returned: finish it, or delete that "
                    "folder to abandon it")
                return 1
    out = output_name(dv)
    target = os.path.join(os.path.dirname(dv), out)
    if os.path.exists(target) and os.path.realpath(target) != os.path.realpath(dv):
        log(f"[ERROR] {target} already exists: a repair of {os.path.basename(dv)} would replace it. Start the "
            "session on that file, if it is this tape's repaired DV.")
        return 1
    before = P.input_identity(dv)
    log(f"Reading {dv} whole ({size / 2 ** 30:.1f} GiB): its SHA-256, and from it the repairs that made it")
    sha256 = file_sha256(dv, log, "read")
    if P.input_identity(dv) != before:
        log(f"[ERROR] {dv} changed while it was read: nothing started")
        return 1
    layers = layers_of(dv, sha256)
    if layers["start"] == "incomplete":
        for line in history_lines(dv, sha256, layers):
            log(line)
        log(f"[ERROR] {dv}: a record folder of a repair that made it is missing, so the frames it repaired are "
            "not known: copy it back beside the DV first")
        return 1
    problem = state_problem(dv, layers, record, unrepaired)
    if problem:
        for line in history_lines(dv, sha256, layers):
            log(line)
        log(f"[ERROR] {problem}")
        return 1
    history = [os.path.basename(dv)] + [x["input_name"] for x in layers["chain"]]
    if os.path.basename(capture) not in history:
        log(f"[ERROR] the findings of {tape} were made on {capture}, which is neither this DV nor an input in its "
            f"history ({', '.join(history)}): their frame numbers are not known to be this file's")
        return 1
    os.makedirs(sessions, exist_ok=True)
    stamp = f"{tape}_{datetime.now().strftime('%Y%m%d_%H%M%S')}"
    folder, n = os.path.join(sessions, stamp), 1
    while os.path.exists(folder):
        n += 1
        folder = os.path.join(sessions, f"{stamp}_{n}")
    os.makedirs(folder)
    keys = ("name", "version", "input_name", "input_sha256", "output_sha256", "frames", "total")
    s = {"version": 1, "tool": f"apply_repairs.py {__version__}", "tape": tape, "dv": dv, "findings": findings,
         "findings_capture": capture, "out": out,
         "started_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
         "input": dict(before, sha256=sha256, frames=size // FRAME_BYTES),
         "layers": [{k: x[k] for k in keys} for x in layers["chain"]], "start": layers["start"],
         "inactive": [{"name": y["name"], "why": why} for y, why in layers["inactive"]], "unread": layers["unread"],
         "later": layers["later"], "made_from_this": layers["made_from_this"],
         "state_named": os.path.basename(os.path.normpath(record)) if record else "unrepaired" if unrepaired else None,
         "folder": folder}
    save_session(s)
    protected = chain_protected(os.path.dirname(dv), layers["chain"])
    log(f"\nSession {folder}")
    log(f"   Tape {tape}: {dv}, {size // FRAME_BYTES} frames")
    for line in history_lines(dv, sha256, layers):
        log(line)
    if protected:
        log(f"   Repaired before, left as they are unless named with --repair-again: {len(protected)} frame(s), "
            f"{moments(protected, 12)}")
    me, viewer = os.path.relpath(os.path.abspath(__file__)), os.path.relpath(os.path.join(HERE, "preview_repairs.py"))
    previews, _ = session_paths(folder)
    log("\nNext:")
    log("1. Draw this tape's previews from this DV:")
    log(f"   {shlex.join(['python3', viewer, 'build', '--session', folder])}")
    log("2. Look at them, and give each frame to repair its verdict:")
    log(f"   {shlex.join(['python3', viewer, 'serve', '--dir', previews])}")
    log("3. What a run would repair:")
    log(f"   {shlex.join(['python3', me, 'session', 'plan', '--session', folder, '--details'])}")
    return 0


def session_problem(s: dict) -> str:
    """Why a session cannot be planned or run now, said; "" when it can."""
    if session_stage(s) == "returned":
        return (f"this session is returned: its repair is in the archive ({s.get('record')}). To repair the tape "
                "again, start a new session on the DV as it is now.")
    changed = input_changed(s)
    if changed:
        return f"{changed}: start a new session on it"
    previews, _ = session_paths(s["folder"])
    try:
        drawn = P.built_for(previews)
    except (OSError, ValueError) as exc:
        return f"the session's previews cannot be read ({exc})"
    if not drawn or drawn.get("session") != s["folder"] or drawn.get("dv") != s["dv"]:
        viewer = os.path.relpath(os.path.join(HERE, "preview_repairs.py"))
        return ("the session's previews are not built: " + shlex.join(["python3", viewer, "build", "--session",
                                                                        s["folder"]]))
    return ""


def again_problem(s: dict, again) -> str:
    """Why frames named with --repair-again cannot be, said; "" when each
    was repaired by a layer of the session's DV."""
    protected = session_earlier(s)["protected"]
    wrong = sorted(set(again) - set(protected))
    return (f"--repair-again {', '.join(map(str, wrong))}: not repaired before in {s['dv']} -- only a frame a "
            "repair made in it is named so") if wrong else ""


def session_plan(folder: str, details: bool = False, again=(), log=say) -> int:
    s = load_session(folder)
    problem = session_problem(s) or again_problem(s, again)
    if problem:
        log(f"[ERROR] {problem}")
        return 1
    protected = session_earlier(s)["protected"]
    log(f"Session {s['folder']}")
    log(f"   Tape {s['tape']}: {s['dv']}, {s['input']['frames']} frames, unchanged since the session began "
        f"(read whole then, {s['started_at']})")
    for line in history_lines(s["dv"], s["input"]["sha256"], session_layers(s)):
        log(line)
    log(f"   Repaired before, left as they are unless named with --repair-again: {len(protected)} frame(s)"
        + (f", {moments(protected)}" if protected else ""))
    previews, _ = session_paths(s["folder"])
    return plan_command(s["findings"], previews, [s["tape"]], log, details, s, again)


def session_run(folder: str, again=(), log=say) -> int:
    s = load_session(folder)
    previews, work = session_paths(s["folder"])
    t = session_tape(s)
    if session_stage(s) == "returned":
        log(f"{s['folder']}: returned {s['returned_at']}; its record is {s.get('record')}. Nothing to do.")
        return 0
    changed = input_changed(s)
    if changed and t.reached("verified"):
        me = os.path.relpath(os.path.abspath(__file__))
        log(f"[ERROR] {changed}. If copy_back.sh copied the repair back, finish with:")
        log(f"   {shlex.join(['python3', me, 'session', 'return', '--session', s['folder']])}")
        return 1
    problem = session_problem(s) or again_problem(s, again)
    if problem:
        log(f"[ERROR] {problem}")
        return 1
    code = run(s["findings"], previews, work, [s["tape"]], log=log, session=s, again=again)
    t = session_tape(s)
    if t.reached("verified"):
        s.update(record=t.state["artifacts"], output_sha256=t.state["output_sha256"])
        save_session(s)
    return code


def session_steps(t: Tape, s: dict) -> list[str]:
    """A session's verified repair: its copy_back.sh written, and the steps
    to review and archive it said."""
    write_copy_back(os.path.join(s["folder"], COPY_BACK), t, s)
    return ["", f"Repaired and verified: {t.copy}", f"   its record folder: {t.artifacts}/",
            f"   (state.json \"artifacts\": {t.state['artifacts']})", "",
            "1. Review before copying back -- each repaired place in turn, those to look at hardest listed first:",
            f"   python3 {q(os.path.relpath(os.path.join(HERE, 'review_repairs.py')))} {q(t.artifacts)}", "",
            *session_copy_steps(t, s, 2)]


def session_copy_steps(t: Tape, s: dict, number: int) -> list[str]:
    """Archiving a session's verified repair with its copy_back.sh, numbered
    from `number`: into the capture's folder, then on to the mirror; and how
    to undo it."""
    there = os.path.dirname(s["dv"])
    script = os.path.join(s["folder"], COPY_BACK)
    me = os.path.relpath(os.path.abspath(__file__))
    log_of = lambda what: os.path.join(s["folder"], f"copy_back_{what}.log")    # noqa: E731
    return [f"{number}. Read {script}, then copy both into {there}:",
            f"   bash {q(script)} archive 2>&1 | tee {q(log_of('archive'))}",
            "   A drive mounted read-only is remounted read-write for the copy alone. It ends with `session",
            f"   return`: the DV there must be this repair's output byte for byte (SHA-256 {t.state['output_sha256']}),",
            "   the record folder the same file for file. Stopped part way, run it again: the work copy is kept",
            "   until that check passes.", "",
            f"{number + 1}. Then copy both on to the mirror drive's folder, and check them there:",
            f"   bash {q(script)} mirror /path/to/mirror/folder 2>&1 | tee {q(log_of('mirror'))}", "",
            "Undo later, the newest layer first (drive writable; changes that DV IN PLACE):",
            f"   python3 {q(me)} backout --dv {q(os.path.join(there, t.state['out']))} "
            f"--record {q(os.path.join(there, t.state['artifacts']))}"]


def write_copy_back(path: str, t: Tape, s: dict) -> None:
    """The session's copy_back.sh: `archive` and `mirror DIR`, as
    session_steps says them."""
    values = {"SESSION": s["folder"], "THERE": os.path.dirname(s["dv"]), "DV": t.state["out"],
              "RECORD": t.state["artifacts"], "WORK_DV": t.copy, "WORK_RECORD": t.artifacts,
              "TOOL": os.path.abspath(__file__), "OUTPUT_SHA256": t.state["output_sha256"]}
    text = COPY_BACK_SCRIPT.replace("@TAPE@", s["tape"]).replace("@VALUES@", "\n".join(
        f"{k}={shlex.quote(v)}" for k, v in values.items()))
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(path + ".tmp", 0o755)
    os.replace(path + ".tmp", path)


COPY_BACK_SCRIPT = r"""#!/usr/bin/env bash
# Copy back the repair of tape @TAPE@ made in a repair session (apply_repairs.py
# session), and copy it on to a mirror drive. Written when the repair was verified.
{
VERSION=1.0.0
@VALUES@
REMOUNTED=

usage() {
    cat <<'EOF'
Usage: copy_back.sh archive
       copy_back.sh mirror DIR

Description:
  archive     Copy the repaired DV and its record folder from the session's work
              folder into the capture's folder, then run `apply_repairs.py session
              return`: the DV there must be the repair's output byte for byte (its
              whole SHA-256), the record folder the same file for file. The
              session is then returned, and its work copy deleted.
  mirror DIR  Once returned: copy both from the capture's folder into DIR, the
              mirror drive's folder; compare the record folders; check the DV
              there with `apply_repairs.py archive-check`.

  rsync --ignore-times copies the DV whatever its size and modification time:
  a repair keeps both, so a plain rsync would skip it. A drive mounted
  read-only is remounted read-write for the copy alone, and read-only again
  when the copy ends, fails or is stopped.

Options:
  -h, --help     show this help
  -V, --version  show the version
EOF
}

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

# mount_state DIR: "ro" or "rw", as DIR's mount is now -- the one a write
# there meets, however many mounts are stacked on its mount point.
mount_state() {
    python3 -c 'import os, sys; print("ro" if os.statvfs(sys.argv[1]).f_flag & os.ST_RDONLY else "rw")' "$1"
}

# release: the drive writable remounted read-write, read-only again --
# fails, the drive still named for the exit to try again, unless read-only
# is confirmed.
release() {
    local drive=$REMOUNTED state
    [[ -n $drive ]] || return 0
    sudo mount -o remount,ro "$drive" || true
    state=$(mount_state "$drive") || state=unknown
    if [[ $state != ro ]]; then
        echo "[ERROR] $drive is not read-only again (it is $state): remount it read-only by hand" \
            "(sudo mount -o remount,ro $drive); nothing after the copy was done" >&2
        return 1
    fi
    REMOUNTED=
    echo "$drive: mounted ro"
}

# on_exit: the drive released whatever ends the script, and the script
# failed when it cannot be.
on_exit() {
    local status=$?
    release || status=1
    exit "$status"
}

# writable DIR: the one mount DIR is on remounted read-write when it is
# read-only, read-only again (release) when this script ends.
writable() {
    local drive state
    drive=$(stat -c %m -- "$1") || die "cannot find the mount $1 is on"
    if [[ -z $drive || $drive == *$'\n'* ]] || ! mountpoint -q -- "$drive"; then
        die "cannot tell the one mount $1 is on (found: ${drive:-nothing})"
    fi
    state=$(mount_state "$1") || die "cannot tell how $drive is mounted"
    case $state in
        rw) return 0 ;;
        ro) ;;
        *) die "cannot tell how $drive is mounted (found: $state)" ;;
    esac
    REMOUNTED=$drive
    trap on_exit EXIT
    trap 'exit 130' INT TERM
    sudo mount -o remount,rw "$drive"
    [[ $(mount_state "$1") == rw ]] || die "$drive is still read-only"
}

archive() {
    python3 "$TOOL" session status --session "$SESSION" --require verified
    writable "$THERE"
    rsync -av --ignore-times -- "$WORK_DV" "$WORK_RECORD" "$THERE"/
    release
    python3 "$TOOL" session return --session "$SESSION"
}

mirror() {
    local to=$1
    [[ -d $to ]] || die "$to is not a folder: is its drive mounted?"
    [[ $(realpath -- "$to") != "$(realpath -- "$THERE")" ]] || die "$to is the capture's own folder"
    python3 "$TOOL" session status --session "$SESSION" --require returned
    writable "$to"
    rsync -av --ignore-times -- "$THERE/$DV" "$THERE/$RECORD" "$to"/
    release
    diff -r -- "$THERE/$RECORD" "$to/$RECORD"
    echo "The record folders are the same: $RECORD"
    python3 "$TOOL" archive-check --dv "$to/$DV" --record "$to/$RECORD"
    echo "MIRROR OK: $to/$DV is the repair's output, SHA-256 $OUTPUT_SHA256"
}

main() {
    set -euo pipefail
    case ${1:-}:$# in
        -h:1 | --help:1) usage ;;
        -V:1 | --version:1) echo "copy_back.sh $VERSION" ;;
        archive:1) archive ;;
        mirror:2) mirror "$2" ;;
        *)
            echo "[ERROR] give archive, or mirror DIR" >&2
            echo "Try 'copy_back.sh --help' for more information." >&2
            return 2
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
"""


def session_return(folder: str, log=say) -> int:
    """A session's repair, copied back beside its DV, checked there --
    the DV's whole SHA-256 the repair's output, its record folder the same
    file for file and the DV's newest layer -- and the session returned,
    its work copy deleted."""
    s = load_session(folder)
    t = session_tape(s)
    script = os.path.join(s["folder"], COPY_BACK)
    if not t.reached("verified"):
        me = os.path.relpath(os.path.abspath(__file__))
        log(f"[ERROR] nothing repaired and verified in {s['folder']} yet: "
            f"{shlex.join(['python3', me, 'session', 'run', '--session', s['folder']])}")
        return 1
    there = os.path.dirname(s["dv"])
    dv, record = os.path.join(there, t.state["out"]), os.path.join(there, t.state["artifacts"])
    if not os.path.isdir(record) or not os.path.isfile(dv) or (
            os.path.realpath(dv) == os.path.realpath(s["dv"]) and not input_changed(s)):
        log(f"[ERROR] the repair is not copied back into {there} yet: bash {q(script)} archive")
        return 1
    for leftover in sorted(glob.glob(os.path.join(glob.escape(there), "." + glob.escape(t.state["out"]) + ".*"))):
        log(f"[WARN] {leftover}: a partial copy, left by a copy stopped part way -- delete it")
    if os.path.isdir(t.artifacts):
        unlike = artifacts_unlike(t.artifacts, record)
        if unlike:
            log(f"[ERROR] {record} is not this repair's record folder, whole: {len(unlike)} file(s) missing or "
                f"different (first {unlike[:5]}). Copy it back again: bash {q(script)} archive")
            return 1
    problems, sha256, _ = check_archive(dv, record, log)
    if sha256 and sha256 != t.state["output_sha256"]:
        problems.append(f"{dv} is not this session's repair: SHA-256 {sha256}, not {t.state['output_sha256']}")
    if problems:
        for p in problems:
            log(f"[ERROR] {p}")
        log(f"Not returned. Copy it back again: bash {q(script)} archive")
        return 1
    if t.stage != "returned":
        t.save(stage="returned", returned_to=there,
               returned_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    clean_up(t)
    s.update(record=t.state["artifacts"], output_sha256=t.state["output_sha256"], returned_at=t.state["returned_at"])
    save_session(s)
    log(f"RETURNED: {dv} is this repair's output byte for byte, its newest layer {t.state['artifacts']}; "
        f"the work copy is deleted ({t.dir}).")
    log("Next, the mirror drive:")
    log(f"   bash {q(script)} mirror /path/to/mirror/folder 2>&1 | "
        f"tee {q(os.path.join(s['folder'], 'copy_back_mirror.log'))}")
    return 0


def session_status(folder: str | None, sessions: str, require: str | None = None, log=say) -> int:
    if folder:
        found = [load_session(folder)]
    else:
        found = []
        for path in sorted(glob.glob(os.path.join(glob.escape(os.path.abspath(os.path.expanduser(sessions))), "*",
                                                  P.SESSION))):
            with contextlib.suppress(Refused):
                found.append(load_session(os.path.dirname(path)))
    for s in found:
        stage = session_stage(s)
        t = session_tape(s)
        log(f"{os.path.basename(s['folder']):58} {stage}")
        if folder:
            log(f"   DV: {s['dv']} (SHA-256 {s['input']['sha256']} when the session began)")
            log(f"   layers then: {', '.join(x['name'] for x in s['layers']) or 'none (a first repair)'}")
            if t.state.get("artifacts") or s.get("record"):
                log(f"   record folder: {s.get('record') or t.state['artifacts']}")
            if t.state.get("output_sha256"):
                log(f"   output SHA-256: {t.state['output_sha256']}")
            if s.get("returned_at"):
                log(f"   returned {s['returned_at']}")
    if require and folder and session_stage(found[0]) != require:
        log(f"[ERROR] the session is {session_stage(found[0])}, not {require}")
        return 1
    return 0


def load_record(record_dir: str) -> tuple[dict, list[str], dict[int, dict]]:
    with open(os.path.join(record_dir, RECORD), encoding="utf-8") as fh:
        record = json.load(fh)
    return record, read_manifest(os.path.join(record_dir, MANIFEST)), {int(f["frame"]): f for f in record["frames"]}


def later_layers(dv: str, record_dir: str, record: dict) -> list[str]:
    """The record folders beside `record_dir` made on top of this record's
    output into a file of `dv`'s name -- from its output (by SHA-256), or
    from the output of one of those, and so on -- newest first: the layers
    to back out before this one."""
    record_dir = os.path.normpath(record_dir)
    others = [(os.path.basename(os.path.dirname(path)), r) for path, r in earlier_records(record_dir)
              if os.path.dirname(path) != record_dir and "frames" in r]
    outputs, found = {(record.get("output") or {}).get("sha256")} - {None}, []
    grown = True
    while grown:
        grown = False
        for name, r in others:
            if name not in found and (r.get("source") or {}).get("sha256") in outputs \
                    and (r.get("output") or {}).get("name") == os.path.basename(dv):
                found.append(name)
                outputs.add((r.get("output") or {}).get("sha256"))
                grown = True
    return found[::-1]


def verify_command(dv: str, record_dir: str, log=say) -> int:
    """Every frame of `dv` against one record: the record's input, or as it
    repaired it -- frames backed out pass, and are counted. Whether the
    file is that repair's exact output is said, and decides nothing here
    (archive-check's)."""
    record, source, frames = load_record(record_dir)
    result = check_file(dv, source, frames, log, "checking every frame")
    if result["sha256"] == (record.get("output") or {}).get("sha256"):
        log(f"{dv}: byte for byte the file this record made (SHA-256 {result['sha256']})")
    elif result["sha256"]:
        log(f"{dv}: not byte for byte the file this record made -- frames backed out, or another repair on top "
            "(as frames that differ); archive-check is the check of an archived copy")
    log(f"{dv}: {result['unchanged']} frame(s) the capture's own, {result['repaired']} repaired as recorded"
        + (f", {len(result['backed_out'])} backed out to the capture's ({spans(result['backed_out'])})"
           if result["backed_out"] else ""))
    if result["differ"]:
        log(f"[ERROR] {len(result['differ'])} frame(s) are neither: {result['differ'][:20]}")
        return 1
    return 0


def backout(dv: str, record_dir: str, frames=None, log=say) -> int:
    """The frames named (or every one repaired) put back as captured, in
    place. Nothing is written unless the whole file is first found to be
    this record's input or output, frame by frame -- every frame as the
    record repaired it or as it was before, every other its input's -- and
    every frame to be put back is kept whole in the record: a later layer
    still in the file (later_layers, to be backed out first, the newest
    first), or any other change, and nothing is written. The file keeps its
    modification time, as a repair keeps its capture's. Then every frame
    checked again, and the backing out logged beside the record."""
    record, source, repaired = load_record(record_dir)
    chosen = sorted(repaired) if not frames else sorted(int(f) for f in frames)
    unknown = [f for f in chosen if f not in repaired]
    if unknown:
        log(f"[ERROR] not repaired by this record: {unknown}")
        return 2
    before = check_file(dv, source, repaired, log, "checking every frame before writing")
    if before["differ"]:
        later = later_layers(dv, record_dir, record)
        log(f"[ERROR] {len(before['differ'])} frame(s) of {dv} are neither as this record repaired them nor as "
            f"they were before it (first {before['differ'][:10]})" + (
                f"; later repairs of this file are beside it -- back them out first, the newest first: "
                f"{', '.join(later)}" if later else "") + ": nothing written")
        return 1
    todo, kept = [], {}
    with open(dv, "rb") as fh:
        for f in chosen:
            fh.seek(f * FRAME_BYTES)
            h = sha(fh.read(FRAME_BYTES))
            if h == repaired[f]["repaired_sha256"]:
                todo.append(f)
            elif h != repaired[f]["original_sha256"]:
                log(f"[ERROR] frame {f} of {dv} is neither as repaired nor as captured: nothing written")
                return 1
    for f in todo:
        try:
            kept[f] = read_frame(os.path.join(record_dir, repaired[f]["original"]), 0)
        except (OSError, RuntimeError):
            kept[f] = b""
        if sha(kept[f]) != repaired[f]["original_sha256"]:
            log(f"[ERROR] frame {f} as captured is not kept whole in {record_dir} "
                f"({repaired[f]['original']}): nothing written")
            return 1
    st = os.stat(dv)
    with open(dv, "r+b") as fh:
        for f in todo:
            fh.seek(f * FRAME_BYTES)
            fh.write(kept[f])
        fh.flush()
        os.fsync(fh.fileno())
    os.utime(dv, ns=(st.st_atime_ns, st.st_mtime_ns))
    log(f"{len(todo)} frame(s) put back as captured ({spans(todo)})")
    result = check_file(dv, source, repaired, log, "checking every frame")
    log_path = os.path.join(record_dir, "backout.json")
    entries = []
    with contextlib.suppress(OSError, ValueError):
        with open(log_path, encoding="utf-8") as fh:
            entries = json.load(fh)
    entries.append({"at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "file": dv, "frames": todo,
                    "as_captured_now": result["backed_out"]})
    write_json(log_path, entries)
    if result["differ"]:
        log(f"[ERROR] {len(result['differ'])} frame(s) are neither as repaired nor as captured: {result['differ'][:20]}")
        return 1
    if len(result["backed_out"]) == len(repaired):
        log("Every frame repaired is as captured again: the file is the capture's, byte for byte "
            f"(SHA-256 {record['source']['sha256']}).")
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    def sources(s):
        s.add_argument("--previews", default=DEFAULT_PREVIEWS, help=f"the repair previews (default: {DEFAULT_PREVIEWS})")
        s.add_argument("--findings", default=DEFAULT_FINDINGS, help=f"the findings tree (default: {DEFAULT_FINDINGS})")
        s.add_argument("--tape", action="append", help="only this tape (as the previews name it); again for more")
    s = sub.add_parser("plan", help="what a run would repair, tape by tape, and what it would refuse")
    sources(s)
    s.add_argument("--details", action="store_true", help="also list every frame's rows and preview diagnostics")
    s = sub.add_parser("run", help="repair the tapes in turn, stopping after each for it to be copied back")
    sources(s)
    s.add_argument("--work", default=DEFAULT_WORK, help=f"the work folder (default: {DEFAULT_WORK})")
    s.add_argument("--to", help="where a repaired tape is copied back (default: beside its capture)")
    s.add_argument("--keep-going", action="store_true", help="go on to the next tape without waiting for the copy back")
    s = sub.add_parser("status", help="each tape's stage")
    s.add_argument("--work", default=DEFAULT_WORK)
    for name, text in (("verify", "check a repaired DV against its record"),
                       ("backout", "put repaired frames back as captured, in place")):
        s = sub.add_parser(name, help=text)
        s.add_argument("--dv", required=True, help="the repaired DV")
        s.add_argument("--record", required=True, help="its artifacts folder (with repair_record.json)")
        if name == "backout":
            s.add_argument("--frame", type=int, action="append", help="only this frame; again for more")
    s = sub.add_parser("archive-check", help="whether a DV is exactly the output of the newest repair in its "
                                             "history, and that history's record folders whole")
    s.add_argument("--dv", required=True, help="the DV in the archive")
    named = s.add_mutually_exclusive_group()
    named.add_argument("--record", help="the record folder that must be its newest repair -- needed to accept it "
                                        "as it is when later repairs of it are beside it")
    named.add_argument("--unrepaired", action="store_true", help="it must be no repair's output (every repair of "
                                                                 "it backed out)")
    s = sub.add_parser("session", help="one tape's repair, from the DV named to the archive and its mirror")
    actions = s.add_subparsers(dest="action", required=True)
    a = actions.add_parser("start", help="a session for one tape, on the DV given, read whole")
    a.add_argument("--tape", required=True, help="the tape, as the findings tree names it")
    a.add_argument("--dv", required=True, help="the DV to repair: the capture, or its repaired file")
    a.add_argument("--findings", default=DEFAULT_FINDINGS, help=f"the findings tree (default: {DEFAULT_FINDINGS})")
    a.add_argument("--sessions", default=DEFAULT_SESSIONS, help=f"where sessions are kept (default: {DEFAULT_SESSIONS})")
    named = a.add_mutually_exclusive_group()
    named.add_argument("--record", help="the record folder whose output the DV must be, as its newest repair -- "
                                        "needed when later repairs of it are beside it")
    named.add_argument("--unrepaired", action="store_true", help="the DV must be no repair's output (every "
                                                                 "repair of it backed out)")
    for name, text in (("plan", "what a run would repair from the session's previews"),
                       ("run", "repair the session's DV on a copy, and verify it")):
        a = actions.add_parser(name, help=text)
        a.add_argument("--session", required=True, help="the session's folder")
        a.add_argument("--repair-again", type=int, action="append", default=[], metavar="N",
                       help="repair frame N again, on top of the earlier repair it has; again for more")
        if name == "plan":
            a.add_argument("--details", action="store_true", help="also list every frame's rows and checks")
    a = actions.add_parser("return", help="check the repair copied back, and finish the session")
    a.add_argument("--session", required=True, help="the session's folder")
    a = actions.add_parser("status", help="each session's stage, or one's in full")
    a.add_argument("--session", help="the session's folder (default: every session)")
    a.add_argument("--require", choices=SESSION_STAGES, help="with --session: fail unless it is at this stage")
    a.add_argument("--sessions", default=DEFAULT_SESSIONS, help=f"where sessions are kept (default: {DEFAULT_SESSIONS})")
    args = p.parse_args(argv)
    if (args.cmd in ("plan", "run") or args.cmd == "session" and args.action in ("plan", "run")) \
            and not shutil.which("ffmpeg"):
        print("[ERROR] apply_repairs.py needs ffmpeg", file=sys.stderr)
        return 2
    if args.cmd == "session" and args.action == "status" and args.require and not args.session:
        print("[ERROR] --require needs --session", file=sys.stderr)
        print(f"Try '{p.prog} session status --help' for more information.", file=sys.stderr)
        return 2
    try:
        if args.cmd == "archive-check":
            return archive_check(args.dv, args.record, unrepaired=args.unrepaired)
        if args.cmd == "session":
            if args.action == "start":
                return session_start(args.tape, args.dv, args.findings, args.sessions, record=args.record,
                                     unrepaired=args.unrepaired)
            if args.action == "plan":
                return session_plan(args.session, args.details, args.repair_again)
            if args.action == "run":
                return session_run(args.session, args.repair_again)
            if args.action == "return":
                return session_return(args.session)
            return session_status(args.session, args.sessions, args.require)
        if args.cmd == "plan":
            return plan_command(args.findings, args.previews, args.tape, details=args.details)
        if args.cmd == "run":
            return run(args.findings, args.previews, os.path.abspath(os.path.expanduser(args.work)), args.tape,
                       args.to, args.keep_going)
        if args.cmd == "status":
            return status(os.path.abspath(os.path.expanduser(args.work)))
        if args.cmd == "verify":
            return verify_command(args.dv, args.record)
        return backout(args.dv, args.record, args.frame)
    except KeyboardInterrupt:
        print("\nStopped. Run again to take it up where it left off.", file=sys.stderr, flush=True)
        return 130
    except Refused as exc:
        print(f"[ERROR] {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
