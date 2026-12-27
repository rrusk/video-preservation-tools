#!/usr/bin/env python3
"""Keep a raw DV capture's sound with its own pictures through an encode.

Each DV frame holds the sound of its own picture, in a number of samples that
need not average the sampling rate's. FFmpeg's DV demuxer times that sound by
counting samples and returns to the picture's time once the two are a whole
frame apart, so an encode that takes its timestamps has sound up to one DV
frame from its picture. `plan` prints an audio filter that times every sample
from the frame that holds it instead; no sample is added, dropped or changed.
`check` measures a finished file at every picture.

The filter follows the counts FFmpeg reads from the frames with straight lines, each held within
SPREAD_SECONDS of every frame it covers. Captures with different audio clocks
joined into one DV therefore each get their own timing.

Only raw DV is accepted. Audio beside DV pictures in an AVI or Matroska file is
a stream with its own timestamps, whose offset may be intended.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys

from dv_audio_drift import FRAME_SECONDS, MINIMUM, compare_timing, is_dv_frame

__version__ = "1.0.0"

SPREAD_SECONDS = 0.004            # a quarter of a 59.94 fps picture
CLIP_TAIL_FRAMES = 3              # a -t clip cuts each stream at its own packet boundary
NOT_APPLICABLE = 3
REQUIRED_TOOLS = ("ffprobe",)


def is_raw_dv(path):
    with open(path, "rb") as fh:
        return is_dv_frame(fh.read(4))


def ffprobe(path, *options):
    out = subprocess.run(["ffprobe", "-v", "error", *options, "-of", "json", path], capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(f"ffprobe could not read {path}: {out.stderr.strip()}")
    return json.loads(out.stdout)


def decoded_counts(path, stream=0, limit=None):
    """(samples FFmpeg takes from each frame, rate, system) of raw DV.

    A frame repeats its audio header, and the copies can disagree on a damaged
    tape, so the counts are those of FFmpeg's own audio packets: the samples an
    encode is given. A packet's position names the frame it came from."""
    import numpy as np
    video = ffprobe(path, "-select_streams", "v:0", "-show_entries", "stream=height")["streams"][0]
    audio = ffprobe(path, "-select_streams", f"a:{stream}", "-show_entries",
                    "stream=codec_name,sample_rate,channels")["streams"]
    if not audio:
        raise ValueError(f"no audio stream a:{stream}")
    rate, channels = int(audio[0]["sample_rate"]), int(audio[0]["channels"])
    system, size = {480: (60, 120000), 576: (50, 144000)}.get(video["height"], (None, None))
    if (system, rate) not in MINIMUM or audio[0]["codec_name"] != "pcm_s16le":
        raise ValueError(f"unsupported DV format: {video['height']} lines, {audio[0]['codec_name']} at {rate} Hz")
    interval = ["-read_intervals", f"%+#{limit}"] if limit else []
    packets = ffprobe(path, "-select_streams", f"a:{stream}", *interval, "-show_entries",
                      "packet=pos,size")["packets"]
    held = np.array([int(p["pos"]) // size for p in packets], dtype=np.int64)
    counts = np.array([int(p["size"]) // (2 * channels) for p in packets], dtype=np.int64)
    frames = os.path.getsize(path) // size
    if limit:
        frames = min(frames, limit)
    wrong = np.flatnonzero(held[:frames] != np.arange(min(len(held), frames)))
    if len(wrong) or len(held) != frames:
        raise ValueError(f"DV frame {int(wrong[0]) if len(wrong) else min(len(held), frames)} "
                         "has no sound of its own")
    least = MINIMUM[(system, rate)]
    odd = np.flatnonzero((counts < least) | (counts > least + 63))
    if len(odd):
        raise ValueError(f"DV frame {int(odd[0])} holds {int(counts[odd[0]])} samples, not {least} to {least + 63}: "
                         "its audio format is not the one the file starts with")
    return counts, rate, system


def read_counts(path, index=None, limit=None, stream=0):
    """decoded_counts(), from `index` when it holds those of this DV."""
    import numpy as np
    stat = os.stat(path)
    identity = [os.path.realpath(path), str(stat.st_size), str(stat.st_mtime_ns), str(limit), str(stream)]
    if index and os.path.exists(index):
        with np.load(index, allow_pickle=False) as saved:
            if saved["identity"].tolist() == identity:
                return saved["counts"], int(saved["rate"]), int(saved["system"])
    counts, rate, system = decoded_counts(path, stream, limit)
    if index:
        with open(index, "wb") as fh:
            np.savez_compressed(fh, identity=identity, counts=counts, rate=rate, system=system)
    return counts, rate, system


def knots(counts, system, spread=SPREAD_SECONDS):
    """Frames where the straight lines from samples to pictures meet, the first
    and the end included: no frame's sound starts more than `spread` seconds
    from its picture. A line that strays further is divided where it strays most."""
    import numpy as np
    held = np.r_[0, np.cumsum(counts, dtype=np.int64)]
    allowed = spread / float(FRAME_SECONDS[system])
    found, todo = {0, len(counts)}, [(0, len(counts))]
    while todo:
        a, b = todo.pop()
        if b - a < 2:
            continue
        at = a + (held[a:b + 1] - held[a]) * ((b - a) / (held[b] - held[a]))
        stray = np.abs(at - np.arange(a, b + 1))
        worst = int(np.argmax(stray))
        if stray[worst] > allowed:
            found.add(a + worst)
            todo += [(a, a + worst), (a + worst, b)]
    return sorted(found)


def audio_filter(counts, system):
    """An asetpts filter giving each frame's samples the time of its picture.
    Its N is the samples already passed, which for raw DV is a frame's first."""
    import numpy as np
    held = np.r_[0, np.cumsum(counts, dtype=np.int64)]
    at = knots(counts, system)
    frame = FRAME_SECONDS[system]

    def lines(first, last):
        if last - first == 1:
            a, b = at[first], at[last]
            return f"({a}+(N-{held[a]})*{b - a}/{held[b] - held[a]})"
        middle = (first + last) // 2
        return f"if(lt(N,{held[at[middle]]}),{lines(first, middle)},{lines(middle, last)})"

    return f"asetpts='{lines(0, len(at) - 1)}*{frame.numerator}/{frame.denominator}/TB'"


def packet_tracks(path):
    """Audio and picture packets of a file whose audio is PCM, in the form
    compare_timing() takes."""
    import numpy as np

    def read(stream, entries):
        return ffprobe(path, "-select_streams", stream, "-show_entries", entries)

    stream = read("a:0", "stream=channels,bits_per_sample")["streams"][0]
    block = int(stream["channels"]) * int(stream["bits_per_sample"]) // 8
    audio = read("a:0", "packet=pts_time,size")["packets"]
    video = read("v:0", "packet=pts_time")["packets"]
    return [{"type": "audio", "pts": np.array([float(p["pts_time"]) for p in audio]), "media_start": 0,
             "timescale": 1000, "packet_samples": np.array([int(p["size"]) // block for p in audio])},
            {"type": "video", "pts": np.array([float(p["pts_time"]) for p in video]), "timescale": 1000}]


def tracks_of(path):
    from mp4_timing import read_timing
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
                          "stream=codec_name", "-of", "default=nw=1:nk=1", path], capture_output=True, text=True)
    codec = out.stdout.strip()
    if codec == "aac":
        return read_timing(path)
    if codec.startswith("pcm_"):
        return packet_tracks(path)
    raise ValueError(f"cannot place {codec or 'unknown'} audio; AAC and PCM are supported")


def placement(counts, rate, system, tracks, per_frame, clip=False):
    """compare_timing() for a whole encode, or for as much as a clip holds."""
    if clip:
        pictures = len(next(t for t in tracks if t["type"] == "video")["pts"])
        whole = min(pictures // per_frame, len(counts)) - CLIP_TAIL_FRAMES
        if whole < 1:
            raise ValueError("the clip is too short to measure")
        counts = counts[:whole]
        tracks = [dict(t, pts=sorted(t["pts"])[:whole * per_frame]) if t["type"] == "video" else t for t in tracks]
    return compare_timing(counts, rate, system, tracks, per_frame=per_frame)


def check(args):
    import numpy as np
    counts, rate, system = read_counts(args.dv, args.index, args.frames, args.audio_stream)
    result = placement(counts, rate, system, tracks_of(args.output), args.pictures_per_frame, args.clip)
    errors, precision = result["added_error_ms"], result["sample_precision_ms"]
    limit = result["picture_interval_ms"]
    over = np.abs(errors) > limit + precision
    worst = int(np.argmax(np.abs(errors)))
    where = f"{abs(errors[worst]):.1f} ms {'late' if errors[worst] > 0 else 'early'} at {result['dv_seconds'][worst]:.3f}s"
    if over.any():
        print(f"[ERROR] A/V placement verification failed: at {int(over.sum())} of {len(errors)} pictures the sound is "
              f"more than {limit:.1f} ms (1 picture) from where the DV holds it; worst {where}, "
              f"first at {result['dv_seconds'][int(np.argmax(over))]:.3f}s.", file=sys.stderr)
        return 1
    print(f"A/V placement: verified (at each of {len(errors)} pictures, the sound the DV holds with it; "
          f"worst {where}; limit {limit:.1f} ms = 1 picture)")
    return 0


def parser():
    top = argparse.ArgumentParser(
        prog="dv_sound_timing.py", formatter_class=argparse.RawDescriptionHelpFormatter,
        description="Time a raw DV capture's sound from the frames that hold it, and check the result.",
        epilog="""Exit status:
  0  the filter was printed, or every picture's sound is in place
  1  the check failed, or a file could not be read or measured
  2  usage error
  3  plan: the timing cannot be taken from the frames; the reason is on stderr

The check compares the sample counts FFmpeg reads with timestamps. It takes the samples to be in
their original order and the pictures to match the DV's, frame for frame.

Dependencies:
  python3, python3-numpy, ffprobe""")
    top.add_argument("-V", "--version", action="version", version=f"dv_sound_timing.py {__version__}")
    sub = top.add_subparsers(dest="command", required=True)
    plan = sub.add_parser("plan", help="print the audio filter for an encode of DV")
    measure = sub.add_parser("check", help="measure OUTPUT, an encode of DV, at every picture")
    measure.add_argument("--pictures-per-frame", type=int, choices=(1, 2), required=True,
                         help="pictures OUTPUT has for each DV frame")
    measure.add_argument("--clip", action="store_true", help="OUTPUT is a preview cut with -t")
    measure.add_argument("output", metavar="OUTPUT")
    for command in (plan, measure):
        command.add_argument("--index", metavar="FILE",
                             help="keep the sample counts read from DV here, and reuse them")
        command.add_argument("--frames", type=int, metavar="N", help="read only the first N frames of DV")
        command.add_argument("--audio-stream", type=int, default=0, metavar="N",
                             help="the audio stream of DV that OUTPUT carries (default 0)")
        command.add_argument("dv", metavar="DV")
    return top


def main(argv):
    args = parser().parse_args(argv)
    try:
        import numpy  # noqa: F401
    except ImportError:
        print("[ERROR] python3-numpy is required to time DV sound", file=sys.stderr)
        return 1
    missing = [t for t in REQUIRED_TOOLS if shutil.which(t) is None]
    if missing:
        print(f"[ERROR] required tool not found: {', '.join(missing)}", file=sys.stderr)
        return 1
    try:
        if not is_raw_dv(args.dv):
            raise ValueError("not raw DV; its audio stream has timestamps of its own")
        if args.command == "check":
            return check(args)
        counts, _, system = read_counts(args.dv, args.index, args.frames, args.audio_stream)
        print(audio_filter(counts, system))
        return 0
    except ValueError as exc:
        print(f"{'[ERROR] A/V placement could not be measured: ' if args.command == 'check' else ''}{exc}",
              file=sys.stderr)
        return NOT_APPLICABLE if args.command == "plan" else 1
    except (OSError, RuntimeError, KeyError, IndexError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
