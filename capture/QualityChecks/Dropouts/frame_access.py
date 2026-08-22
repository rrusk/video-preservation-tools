"""Reading frames and drawing stills for the dropout tools, without an ffmpeg
for every frame.

Deciding one event reads the same frames many times over -- the alignment
check, the anchor search and the stills each fetch them for themselves -- and
a review build decides many events against the same two captures. Started
once per frame, ffmpeg was most of the tools' running time. This module keeps
what was read and reads in blocks, and it assembles each still in a run or
two, while every frame and every pixel stays what one command per frame gave.
judge_dropouts.py and build_dropout_findings.py both use it.
"""
from __future__ import annotations

import collections
import math
import os
import re
import shlex
import subprocess
import sys
from typing import NamedTuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import detect_dropouts as dd            # noqa: E402

# Judging one event reads the same frames many times over -- the alignment
# check, the anchor search and the stills each fetch them for themselves --
# and a review build judges many events against the same two captures. A
# read-only decode is a function of its command and its input alone, so its
# output is kept, keyed by both, and an identical request is answered from
# memory rather than by another ffmpeg. The input is identified by media_key,
# so a file replaced mid-run is read afresh. The oldest results are let go
# beyond DECODE_CACHE_BYTES, which bounds the memory a long tape can take.
DECODE_CACHE_BYTES = 512 * 1024 * 1024
# A read whose ffmpeg (or ffprobe) exits non-zero raises ReadFailed: what it
# wrote before failing is not a frame anything may be measured on, and it is
# not kept, so the next request tries again. Every such run is also counted
# (take_failures), so a caller can tell that a measurement met one even where
# something between caught the exception. A still's tiles and its assembly
# fail the same way: whatever the failed command wrote is removed, so a still
# is only ever what a command that succeeded drew.
_failures = 0


class ReadFailed(RuntimeError):
    """An ffmpeg or ffprobe read that exited non-zero."""


def take_failures() -> int:
    """How many ffmpeg runs have failed since the last call."""
    global _failures
    n, _failures = _failures, 0
    return n


def _ran(proc: subprocess.CompletedProcess, outputs=()) -> subprocess.CompletedProcess:
    """Count and raise for a run that failed, removing `outputs` it may have
    written part or all of."""
    global _failures
    if proc.returncode != 0:
        _failures += 1
        for path in outputs:
            if os.path.exists(path):
                os.remove(path)
        err = proc.stderr.decode("utf-8", "replace") if isinstance(proc.stderr, bytes) else str(proc.stderr or "")
        raise ReadFailed(f"{os.path.basename(str(proc.args[0] if isinstance(proc.args, list) else proc.args))} "
                         f"exited with status {proc.returncode}: {err.strip()[-300:]}")
    return proc

_decoded: collections.OrderedDict = collections.OrderedDict()
_decoded_bytes = 0


def media_key(path: str, st: os.stat_result | None = None) -> tuple:
    """What identifies a file's contents for the caches here and for verdict
    reuse: its path, device and inode, size, and modification and change
    times. A file copied over another, or replaced by one of the same size
    with its modification time carried across, gets a new inode or a new
    change time, so it no longer matches."""
    st = st or os.stat(path)
    return (os.path.abspath(path), st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def decode(cmd: list[str], source: str) -> subprocess.CompletedProcess:
    """subprocess.run(cmd, capture_output=True) for a command that only
    reads `source`, run once per process for each distinct request."""
    global _decoded_bytes
    try:
        st = os.stat(source)
    except OSError:
        return _ran(subprocess.run(cmd, capture_output=True))
    key = (media_key(source, st), tuple(cmd))
    hit = _decoded.get(key)
    if hit is not None:
        _decoded.move_to_end(key)
        return hit
    proc = _ran(subprocess.run(cmd, capture_output=True))
    size = len(proc.stdout or b"") + len(proc.stderr or b"")
    if proc.returncode == 0 and size <= DECODE_CACHE_BYTES:
        _decoded[key] = proc
        _decoded_bytes += size
        while _decoded_bytes > DECODE_CACHE_BYTES:
            _, old = _decoded.popitem(last=False)
            _decoded_bytes -= len(old.stdout or b"") + len(old.stderr or b"")
    return proc


# Raw DV is read by byte offset, and every DV frame is compressed on its own,
# so a frame decodes the same alone or among its neighbours. Frames are
# therefore decoded a block at a time and kept, and the many single-frame
# requests around an event are answered from the block. A block whose decode
# returns the wrong number of frames -- a damaged frame skipped would shift
# every later one -- is decoded again one frame at a time instead.
DV_BLOCK = 64                # frames per decode for thumbnails
DV_BLOCK_FULL = 16           # and for full-size frames
DV_CACHE_BYTES = 256 * 1024 * 1024
_dv_frames: collections.OrderedDict = collections.OrderedDict()
_dv_frames_bytes = 0


def _dv_decode(path: str, first: int, count: int, scale, frame_bytes: int) -> bytes:
    vf = f"-vf scale={scale[0]}:{scale[1]} " if scale else ""
    return _ran(subprocess.run(["bash", "-o", "pipefail", "-c",
                                f"dd if={shlex.quote(path)} bs={frame_bytes} skip={first} count={count} "
                                f"status=none | ffmpeg -nostdin -v error -i - {vf}-pix_fmt gray -f rawvideo -"],
                               capture_output=True)).stdout


def dv_frames(path: str, first: int, count: int, scale=None, frame_bytes: int = 120000) -> list[bytes]:
    """Grey frames first .. first+count-1 of a raw DV file, scaled to `scale`
    (w, h) when given, each as bytes; the list stops early at the end of the
    file or at a frame that does not decode."""
    global _dv_frames_bytes
    try:
        st = os.stat(path)
    except OSError:
        return []
    ident = (media_key(path, st), frame_bytes, scale)
    total = st.st_size // frame_bytes
    size = (scale[0] * scale[1]) if scale else 720 * (576 if frame_bytes == 144000 else 480)
    block = DV_BLOCK if scale and size <= 64 * 48 else DV_BLOCK_FULL
    out = []
    for i in range(max(first, 0), min(first + count, total)):
        key = (ident, i)
        if key not in _dv_frames:
            b0 = i // block * block
            n = min(block, total - b0)
            raw = _dv_decode(path, b0, n, scale, frame_bytes)
            if len(raw) == n * size:
                frames = [raw[k * size:(k + 1) * size] for k in range(n)]
            else:
                frames = []
                for k in range(n):
                    one = _dv_decode(path, b0 + k, 1, scale, frame_bytes)
                    frames.append(one[:size] if len(one) >= size else None)
            for k, f in enumerate(frames):
                _dv_frames[(ident, b0 + k)] = f
                _dv_frames_bytes += len(f) if f else 0
            while _dv_frames_bytes > DV_CACHE_BYTES and len(_dv_frames) > n:
                _, old = _dv_frames.popitem(last=False)
                _dv_frames_bytes -= len(old) if old else 0
        _dv_frames.move_to_end(key)
        f = _dv_frames[key]
        if f is None:
            break
        out.append(f)
    return out


# A DVD frame is read by seeking and keeping the first frame whose timestamp
# reaches the wanted moment. An MPEG seek lands imprecisely: ffmpeg drops
# every frame before the next I-frame it can decode from, so a seek made just
# before the moment can skip past it and return a frame up to a GOP late, and
# which frame comes back depends on where the seek was made. Every request
# for a moment is therefore decoded from one canonical seek point fixed by the
# moment alone: the last point on a DVD_GRID-second grid at least DVD_PREROLL
# seconds earlier, which is more than any DVD GOP. Its frame is accepted only
# if some frame before it was decoded too, so nothing between the landing and
# the moment was skipped; otherwise the seek steps back one grid point. Each
# grid point's decode is kept as a window with each frame's integer pts, and
# a request is answered from it by the rule ffmpeg's select filter applies:
# pts * time base >= the threshold, in double precision. A decode from one
# seek point is the same however many frames it runs to, so a window too
# short for a request is decoded again longer, and the answer to a request
# never depends on which requests came before it.
DVD_PREROLL = 1.5
DVD_GRID = 2.0
DVD_WINDOW_SECS = DVD_PREROLL + DVD_GRID + 0.5
DVD_CACHE_BYTES = 256 * 1024 * 1024
_dvd_windows: collections.OrderedDict = collections.OrderedDict()
_dvd_windows_bytes = 0
_start_times: dict = {}


def _full_size(path: str) -> int:
    w, h = dimensions(path)
    return w * h


def start_time(path: str) -> float:
    """The format start time, which -ss adds to its seek under -copyts."""
    try:
        st = os.stat(path)
        key = media_key(path, st)
    except OSError:
        return 0.0
    if key not in _start_times:
        proc = _ran(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=start_time",
                                    "-of", "default=nw=1:nk=1", path], capture_output=True))
        try:
            _start_times[key] = float(proc.stdout.decode().strip())
        except ValueError:
            _start_times[key] = 0.0        # a file with no start time (N/A)
    return _start_times[key]


def dvd_seek(path: str, threshold: float, back: int = 0) -> float:
    """The canonical seek point, in seconds, for the frame at pts `threshold`
    -- `back` grid points earlier when the first one landed too late."""
    first = math.floor((threshold - start_time(path) - DVD_PREROLL) / DVD_GRID) - back
    return max(0.0, first * DVD_GRID)


def _dvd_window(path: str, seek: str, count: int, scale) -> dict:
    vf = "showinfo" + (f",scale={scale[0]}:{scale[1]}" if scale else "")
    proc = subprocess.run(["ffmpeg", "-nostdin", "-v", "info", "-ss", seek, "-copyts", "-i", path,
                           "-an", "-vf", vf, "-vsync", "passthrough", "-frames:v", str(count),
                           "-pix_fmt", "gray", "-f", "rawvideo", "-"], capture_output=True)
    _ran(proc)
    err = proc.stderr.decode("utf-8", "replace")
    tb = re.search(r"config in time_base: (\d+)/(\d+)", err)
    pts = [int(m) for m in re.findall(r"\bn:\s*\d+\s+pts:\s*(-?\d+)", err)]
    size = (scale[0] * scale[1]) if scale else _full_size(path)
    n = len(proc.stdout) // size
    # Output timing is passthrough, so no frame is repeated or dropped between
    # showinfo and the output, and the frames pair with the first timestamps
    # logged; showinfo also logs the frame after the -frames:v limit. Any
    # other count means the two lists do not pair up, and the window is not
    # used.
    if not tb or len(pts) not in (n, n + 1):
        return {}
    return {"tb": int(tb.group(1)) / int(tb.group(2)), "pts": pts[:n],
            "frames": [proc.stdout[k * size:(k + 1) * size] for k in range(n)], "eof": n < count}


def _dvd_select_once(path: str, seek: str, threshold: str, count: int, scale) -> bytes:
    """The select command itself, for a seek point whose window's frames and
    timestamps did not pair up."""
    vf = f"select='gte(pts*TB,{threshold})'" + (f",scale={scale[0]}:{scale[1]}" if scale else "")
    return decode(["ffmpeg", "-nostdin", "-v", "error", "-ss", seek, "-copyts", "-i", path, "-an",
                   "-vf", vf, "-frames:v", str(count), "-pix_fmt", "gray", "-f", "rawvideo", "-"],
                  path).stdout


def dvd_select(path: str, threshold: str, count: int, scale=None, fps: float = 30000 / 1001) -> bytes:
    """The first `count` grey frames of `path` whose pts * time base reaches
    `threshold` (seconds, as a select filter would spell it), scaled to
    `scale` (w, h) when given, decoded from the canonical seek point."""
    global _dvd_windows_bytes
    try:
        st = os.stat(path)
    except OSError:
        return b""
    ident = (media_key(path, st), scale)
    x = float(threshold)
    for back in range(3):
        seek = dvd_seek(path, x, back)
        seek_s = f"{seek:.3f}"
        key = (ident, seek_s)
        need = count + int(DVD_WINDOW_SECS * fps)
        while True:
            w = _dvd_windows.get(key)
            if w is not None:
                _dvd_windows.move_to_end(key)
            else:
                w = _dvd_window(path, seek_s, need, scale)
                if not w:
                    return _dvd_select_once(path, seek_s, threshold, count, scale)
                _dvd_windows[key] = w
                _dvd_windows_bytes += sum(len(f) for f in w["frames"])
                while _dvd_windows_bytes > DVD_CACHE_BYTES and len(_dvd_windows) > 1:
                    _, old = _dvd_windows.popitem(last=False)
                    _dvd_windows_bytes -= sum(len(f) for f in old["frames"])
            k = next((i for i, p in enumerate(w["pts"]) if float(p) * w["tb"] >= x), None)
            if k is not None and (k + count <= len(w["frames"]) or w["eof"]):
                break
            if k is None and w["eof"]:
                return b""
            # Too short for this request: decode the same seek point further.
            need = max(need, len(w["frames"])) * 2
            _dvd_windows_bytes -= sum(len(f) for f in _dvd_windows.pop(key)["frames"])
        if k > 0 or seek == 0.0:
            return b"".join(w["frames"][k:k + count])
    return b"".join(w["frames"][k:k + count])


_dimensions: dict = {}


def dimensions(path: str) -> tuple[int, int]:
    """dd.probe_dimensions, asked of ffprobe once per file."""
    try:
        key = media_key(path)
    except OSError:
        return dd.probe_dimensions(path)
    if key not in _dimensions:
        _dimensions[key] = dd.probe_dimensions(path)
    return _dimensions[key]


class Tile(NamedTuple):
    """One tile of a still: a frame of `source` -- raw DV by `frame` number,
    otherwise the DVD frame at `secs` (rebased by `start_time`) -- put
    through the filter chain `vf` and written as a PNG at `path`."""
    path: str
    source: str
    is_dv: bool
    frame: int
    secs: float
    start_time: float
    fps: float
    vf: str
    frame_bytes: int = 120000


def render_tiles(tiles: list[Tile]) -> None:
    """Write still tiles, one ffmpeg per source rather than one per tile.

    Each Tile is a DV frame by number, or the DVD frame the dropout tools'
    select picks for that moment, put through its chain and written as a
    PNG. Every tile gets the frame and the chain its own command would
    give it: the DV frames are copied by byte offset into a short file of
    their own (each DV frame decodes alone), and one DVD decode from the
    earliest tile's canonical seek point (dvd_seek) feeds a branch per tile;
    a frame decoded from an earlier seek point is the same frame. A tile
    that gets no frame -- past the end of the file -- is not written."""
    import tempfile
    groups: dict = {}
    for t in tiles:
        groups.setdefault((t.source, t.is_dv, t.frame_bytes if t.is_dv else 0), []).append(t)
    for (src, is_dv, _), group in groups.items():
        cmd = ["ffmpeg", "-nostdin", "-v", "error", "-y"]
        tmp = None
        if is_dv:
            fb = group[0].frame_bytes
            try:
                total = os.path.getsize(src) // fb
            except OSError:
                continue
            group = [t for t in group if 0 <= t.frame < total]
            order = sorted({t.frame for t in group})
            if not order:
                continue
            fd, tmp = tempfile.mkstemp(suffix=".dv")
            with os.fdopen(fd, "wb") as out, open(src, "rb") as fh:
                for f in order:
                    fh.seek(f * fb)
                    out.write(fh.read(fb))
            cmd += ["-i", tmp]
            picks = [f"select='eq(n,{order.index(t.frame)})'" for t in group]
        else:
            thresholds = [f"{t.secs + t.start_time - 0.5 / t.fps:.4f}" for t in group]
            seek = min(dvd_seek(src, float(x)) for x in thresholds)
            cmd += ["-ss", f"{seek:.3f}", "-copyts", "-i", src, "-an"]
            picks = [f"select='gte(pts*TB,{x})'" for x in thresholds]
        # A -vf chain scales bicubic, but a -filter_complex graph defaults to
        # bilinear; naming the flags keeps every tile's pixels what they were.
        graph = f"sws_flags=bicubic;[0:v]split={len(group)}" + "".join(f"[i{k}]" for k in range(len(group))) + ";" + \
            ";".join(f"[i{k}]{pick},{t.vf}[o{k}]" for k, (t, pick) in enumerate(zip(group, picks)))
        cmd += ["-filter_complex", graph]
        for k, t in enumerate(group):
            cmd += ["-map", f"[o{k}]", "-frames:v", "1", t.path]
            if os.path.exists(t.path):
                os.remove(t.path)            # what exists afterwards is this run's
        try:
            _ran(subprocess.run(cmd, capture_output=True), [t.path for t in group])
        finally:
            if tmp:
                os.remove(tmp)


def write_image(cmd: list[str], out: str, data: bytes | None = None) -> bool:
    """Run an ffmpeg command that writes the image `out` (fed `data` on its
    stdin when given): whatever was at `out` before is removed first, and a
    run that fails removes what it wrote and raises ReadFailed, so an image
    that exists afterwards is this run's whole output. True when written."""
    if os.path.exists(out):
        os.remove(out)
    _ran(subprocess.run(cmd, input=data, capture_output=True), [out])
    return os.path.exists(out)


def compose_png(out: str, layout) -> bool:
    """Write a still assembled from PNGs in one ffmpeg run.

    `layout` is a PNG path, or ("h" | "v", [layout, ...]) to stack side by
    side or top to bottom, or ("h", [...], width) to centre a horizontal
    stack on the dark background at that width -- what nested stack_pngs
    calls built through intermediate files, without encoding and decoding
    each of those large images on the way. Every input is taken as RGB, the
    format those intermediate files had, so the pixels come out the same."""
    inputs: list[str] = []
    chains: list[str] = []

    def build(node) -> str:
        if isinstance(node, str):
            inputs.append(node)
            lab = f"i{len(inputs) - 1}"
            chains.append(f"[{len(inputs) - 1}:v]format=rgb24[{lab}]")
            return lab
        kind, items = node[0], node[1]
        width = node[2] if len(node) > 2 else 0
        labs = [build(item) for item in items]
        if not labs:
            raise ValueError("an empty stack")
        body = (f"[{labs[0]}]null" if len(labs) == 1 else
                "".join(f"[{lab}]" for lab in labs) + f"{'hstack' if kind == 'h' else 'vstack'}=inputs={len(labs)}")
        if width and kind == "h":
            body += f",pad={width}:ih:(ow-iw)/2:0:color=0x202020"
        lab = f"n{len(chains)}"
        chains.append(f"{body}[{lab}]")
        return lab

    try:
        root = build(layout)
    except ValueError:
        return False
    if not all(os.path.exists(pth) for pth in inputs):
        return False
    cmd = ["ffmpeg", "-nostdin", "-v", "error", "-y"]
    for pth in inputs:
        cmd += ["-i", pth]
    cmd += ["-filter_complex", "sws_flags=bicubic;" + ";".join(chains), "-map", f"[{root}]",
            "-frames:v", "1", out]
    if os.path.exists(out) and os.path.abspath(out) not in map(os.path.abspath, inputs):
        os.remove(out)                       # what exists afterwards is this run's
    _ran(subprocess.run(cmd, capture_output=True), [out])
    return os.path.exists(out)
