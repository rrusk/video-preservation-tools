#!/usr/bin/env python3
"""Whether an encode's audio keeps to its picture: the post-encode A/V check
of enhance_video.sh, encode_distribution_copy.sh and dvd_transcode.sh.

Each check is held to one picture of the output -- the finest the audio can be
placed against the picture, and what a correct encode keeps to, since a filter
chain changes the picture and not the timeline:

  origin  the programme audio -- its first packet, after the encoder delay the
          container discards -- begins within one picture of the first
          picture, either way.
  delay   the container discards the encoder delay the audio carries. Lost,
          the decoder sounds the encoder's start-up block and the programme
          runs one block late while both streams still begin at zero -- less
          than one picture at 29.97 fps, so the origin check alone cannot see
          it. A muxer that keeps the block may instead start the picture that
          much later (Matroska as ffmpeg 4.4 and mkvmerge write AAC, an MP4
          with -avoid_negative_ts make_zero): the programme still starts with
          the picture, and only the start-up block sounds, before it. That
          passes; a programme moved off the picture by more than the
          container's timestamp rounding does not.
  end     the audio ends where the source's does, measured from the source's
          first presented picture: trimmed, padded or left alone, the source's
          last sample keeps its distance from that picture. Some DVD recorders
          stop the audio before the last picture, so the end comes from the
          source and not from the output's picture. The track counts samples,
          but the end it presents is placed by a container time in whole
          milliseconds (FFmpeg's MP4 edit list, in its movie time scale, and
          Matroska's timestamps), so the end is held to its limit plus that
          millisecond. DV needs this: FFmpeg stamps DV audio by video frame
          and keeps sample time within half a frame of the stamp, so a tape
          whose audio runs short ends half a DV frame early, which at field
          rate is exactly one output picture, and the rounding alone would
          decide it. This is a check of duration, not of lip sync: an end says
          nothing about the sync anywhere before it.

Audio ahead of its picture is the more noticeable fault: sound never precedes
its cause, so the ear rejects it at once, while a small lag reads as distance
(ITU-R BT.1359 puts detectability near 25 ms early against 100 ms late). Early
audio is therefore never allowed more than one picture. A lossy encoder codes
whole blocks and pads the last one, so audio this run encoded may also end one
block late: that is the format, allowed for by name rather than inside a
tolerance.
"""
from __future__ import annotations

from fractions import Fraction
import json
import re
import shutil
import subprocess
import sys

__version__ = "1.0.0"

REQUIRED_TOOLS = ("ffprobe",)
SYNC_PICTURES = 1                          # audio keeps to the picture within one output picture
CODEC_BLOCK = {"aac": 1024, "mp3": 1152}   # samples a lossy encoder codes, and pads its last block, at a time
ENCODER_DELAY = {"aac": 1024}              # leading samples ffmpeg's encoder primes; PCM has none
CLIP_END_ALLOWANCE = 0.150                 # a -t preview cuts each stream at its own packet boundary
TIMESTAMP_SLACK = 0.001                    # Matroska timestamps and FFmpeg's MP4 edit lists count whole milliseconds
PICTURE_START_PACKETS = 64                 # enough packets to see past B-frame reordering

USAGE = """Usage:
  av_sync_check.py [options] OUTPUT SOURCE

Description:
  Check that OUTPUT's audio begins with its first picture, that its container
  discards the encoder delay the audio carries, and that the audio ends where
  SOURCE's does, measured from SOURCE's first presented picture. Each is held
  to one picture of OUTPUT; early audio never gets more, and audio this run
  encoded with a lossy codec may end one codec block late, the block the
  encoder pads its last one to. The end also allows 1 ms either way, the
  millisecond a container places it to.

Options:
  --video-origin SECONDS  Where SOURCE's first presented picture sits on its own
                          timeline: the point OUTPUT's timeline starts from.
                          Required.
  --audio encoded|copied  Whether this run encoded OUTPUT's audio (its encoder's
                          delay is expected) or copied SOURCE's packets (SOURCE's
                          delay is expected). Required.
  --source-stream N       SOURCE's audio stream OUTPUT carries (default 0).
  --genpts                Read SOURCE with -fflags +genpts, as its encode did.
  --clip                  OUTPUT is a preview cut with -t: its audio end is
                          compared with its own picture end, within 150 ms.
  -h, --help              Show this help and exit.
  -V, --version           Show the version and exit.

Output:
  One "A/V origin:", "A/V delay:" and "A/V duration:" line on stdout for each
  check passed, and an [ERROR] line on stderr for each failed or unmeasurable.

Exit status:
  0  every check passed
  1  a check failed, or could not be measured
  2  usage error

Dependencies:
  python3, ffprobe"""


def ms(seconds: float) -> str:
    return f"{seconds * 1000:.1f} ms"


def probe_json(path: str, stream: str, entries: str, flags=()) -> dict | None:
    """The first matching stream's entries, or None when it cannot be read."""
    r = subprocess.run(["ffprobe", "-v", "error", *flags, "-select_streams", stream,
                        "-show_entries", f"stream={entries}", "-of", "json", path],
                       capture_output=True, text=True)
    try:
        return json.loads(r.stdout)["streams"][0] if r.returncode == 0 else None
    except (json.JSONDecodeError, KeyError, IndexError):
        return None


# ffprobe 4.4's compact writer runs a packet's side data on from its last
# field without a separator, so the fields are found by name.
PACKET = re.compile(r"pts=(-?\d+|N/A)\|duration=(-?\d+|N/A)")
PADDING = re.compile(r"discard_padding=(\d+)")


def packet_span(path: str, stream: str, time_base: Fraction, flags=(), count=None, rate=None):
    """(first pts, end) of a stream's packets in seconds, or None when ffprobe
    fails or finds none. The end is where the stream stops presenting: the
    latest pts plus its duration, less the trailing samples a decoder discards
    from that packet when `rate` is given (Opus and Vorbis pad their last
    frame and mark it). A packet without a duration takes the longest seen,
    or the step from the one before when none carries one; a packet without a
    pts is not placed."""
    interval = ["-read_intervals", f"%+#{count}"] if count else []
    r = subprocess.run(["ffprobe", "-v", "error", *flags, "-select_streams", stream, *interval,
                        "-show_entries", "packet=pts,duration:packet_side_data_list", "-of", "compact=p=0", path],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None
    first = end = prev = None
    longest = 0
    for line in r.stdout.splitlines():
        m = PACKET.match(line)
        if not m or m[1] == "N/A":
            continue
        pts = int(m[1])
        if m[2] != "N/A":
            d = int(m[2])
            longest = max(longest, d)
        else:
            d = longest if longest else (pts - prev if prev is not None else 0)
        pad = PADDING.search(line)
        stop = (pts + d) * time_base - (Fraction(int(pad[1])) / rate if pad and rate else 0)
        first = pts if first is None else min(first, pts)
        end = stop if end is None else max(end, stop)
        prev = pts
    if first is None:
        return None
    return float(first * time_base), float(end)


def dv_sound_end(path: str, stream: str, flags=()) -> float | None:
    """Where the last picture of a raw DV file that holds sound ends, or None
    when the file is not raw DV. Its sound ends there with it, however far
    FFmpeg's own audio timestamps, which count samples, are from the pictures."""
    r = subprocess.run(["ffprobe", "-v", "error", *flags, "-show_entries", "format=format_name:stream=r_frame_rate,height",
                        "-select_streams", "v:0", "-of", "json", path], capture_output=True, text=True)
    try:
        info = json.loads(r.stdout)
        if info["format"]["format_name"] != "dv":
            return None
        fps = rate_of(info["streams"][0]["r_frame_rate"])
        size = {480: 120000, 576: 144000}[info["streams"][0]["height"]]
    except (json.JSONDecodeError, KeyError, IndexError):
        return None
    r = subprocess.run(["ffprobe", "-v", "error", *flags, "-select_streams", stream,
                        "-show_entries", "packet=pos", "-of", "default=nw=1:nk=1", path], capture_output=True, text=True)
    held = [int(line) for line in r.stdout.split() if line.isdigit()]
    return float((max(held) // size + 1) / fps) if fps and held and r.returncode == 0 else None


def discarded(path: str, rate: Fraction, time_base: Fraction, stream: str = "a:0", flags=()) -> int | None:
    """Leading samples a decoder of the stream discards: the first packet's
    skip-samples instruction where the demuxer gives one (an MP4 edit list),
    else how far the first packet sits before zero (a Matroska CodecDelay).
    None when the first packet cannot be read."""
    r = subprocess.run(["ffprobe", "-v", "error", *flags, "-select_streams", stream, "-read_intervals", "%+#1",
                        "-show_packets", "-of", "json", path], capture_output=True, text=True)
    try:
        packet = json.loads(r.stdout)["packets"][0]
        for side in packet.get("side_data_list") or []:
            if "skip_samples" in side:
                return int(side["skip_samples"])
        return max(0, round(-int(packet["pts"]) * time_base * rate))
    except (json.JSONDecodeError, KeyError, IndexError, TypeError, ValueError):
        return None


def rate_of(text: str | None) -> Fraction | None:
    try:
        r = Fraction(text)
    except (TypeError, ValueError, ZeroDivisionError):
        return None
    return r if r > 0 else None


def check(output: str, source: str, origin: float, audio: str, stream: int = 0,
          genpts: bool = False, clip: bool = False) -> tuple[list[str], list[str]]:
    """(lines passed, errors) of the three checks on `output`."""
    flags = ("-fflags", "+genpts") if genpts else ()
    passed, errors = [], []

    video = probe_json(output, "v:0", "avg_frame_rate,r_frame_rate,time_base")
    fps = video and (rate_of(video.get("avg_frame_rate")) or rate_of(video.get("r_frame_rate")))
    vtb = video and rate_of(video.get("time_base"))
    picture = vtb and packet_span(output, "v:0", vtb, count=None if clip else PICTURE_START_PACKETS)
    ours = probe_json(output, "a:0", "codec_name,sample_rate,time_base")
    atb = ours and rate_of(ours.get("time_base"))
    rate = ours and rate_of(ours.get("sample_rate"))
    span = atb and packet_span(output, "a:0", atb, rate=rate)
    theirs = probe_json(source, f"a:{stream}", "codec_name,sample_rate,time_base", flags)
    stb = theirs and rate_of(theirs.get("time_base"))
    source_rate = theirs and rate_of(theirs.get("sample_rate"))
    source_end = theirs and dv_sound_end(source, f"a:{stream}", flags)
    if source_end is None and stb and source_rate:
        source_span = packet_span(source, f"a:{stream}", stb, flags, rate=source_rate)
        source_end = source_span and source_span[1]
    if not (fps and picture):
        return passed, [f"[ERROR] A/V verification failed: the picture rate or first picture of {output} "
                        f"could not be read, so the audio cannot be placed against it."]
    if not (rate and span):
        return passed, [f"[ERROR] A/V verification failed: the audio packets of {output} could not be read."]
    if source_end is None:
        return passed, [f"[ERROR] A/V verification failed: the audio packets of stream a:{stream} of "
                        f"{source} could not be read."]

    picture_s = float(1 / fps)
    one = f"{SYNC_PICTURES} picture at {float(fps):.3f} fps"
    limit = SYNC_PICTURES * picture_s
    codec = ours.get("codec_name") or "unknown"
    found = discarded(output, rate, atb)
    if found is None:
        return passed, [f"[ERROR] A/V verification failed: the first audio packet of {output} could not be read."]

    # What the audio carries: the delay its container should discard.
    if audio == "copied":
        expected = discarded(source, source_rate, stb, f"a:{stream}", flags)
        carried, beside = "the copied source's delay", ", as in the copied source"
        unknown = "the delay of the copied source's first audio packet could not be read"
    elif codec.startswith("pcm_"):
        expected, carried = 0, f"none: {codec} has no encoder delay"
        beside = f": {codec} has no encoder delay"
    else:
        expected = ENCODER_DELAY.get(codec)
        carried = f"the {codec.upper()} encoder's delay"
        beside = f": {carried}"
        unknown = f"the encoder delay of {codec} is not known"

    # Origin: the first programme sample against the first picture.
    if expected is None:
        errors.append(f"[ERROR] A/V origin verification failed: {unknown}, so "
                      f"where its sound begins cannot be placed against the picture.")
    else:
        start = span[0] + expected / float(rate)
        offset = start - picture[0]
        where = (f"audio starts at {start:.6f}s, " + ("with" if abs(offset) < 5e-7 else
                 f"{ms(abs(offset))} {'after' if offset > 0 else 'BEFORE'}") + f" the picture at {picture[0]:.6f}s")
        if abs(offset) > limit + 5e-7:
            errors.append(f"[ERROR] A/V origin verification failed: {where}; limit {ms(limit)} = {one}.")
        else:
            passed.append(f"A/V origin:    verified ({where}; limit {ms(limit)} = {one})")

    # Delay: what the container discards against what the audio carries.
    if expected is None:
        errors.append(f"[ERROR] A/V delay verification failed: {unknown}, so "
                      f"whether its container discards it cannot be checked.")
    elif found != expected and abs(offset) <= TIMESTAMP_SLACK:
        passed.append(f"A/V delay:     verified ({found or 'none'} of the {expected} delay samples discarded, and "
                      f"the picture starts {ms(picture[0] - span[0])} after the audio to match: the programme "
                      f"sound starts with it, and the start-up block sounds before the first picture)")
    elif found != expected:
        errors.append(f"[ERROR] A/V delay verification failed: the container discards {found} leading samples, "
                      f"and the audio carries {expected} ({carried}), so a player sounds "
                      f"{ms(abs(expected - found) / float(rate))} of the encoder's "
                      f"{'start-up block' if expected > found else 'programme'} that "
                      f"{'is not programme audio' if expected > found else 'it should play'}; "
                      f"the programme sound starts {ms(abs(offset))} "
                      f"{'after' if offset >= 0 else 'before'} the picture.")
    else:
        passed.append(f"A/V delay:     verified ({found or 'no'} leading samples discarded{beside})")

    # End: where the source's last sample lands on the output timeline.
    block = CODEC_BLOCK.get(codec) if audio == "encoded" else None
    late = limit + (block / float(rate) if block else 0)
    early = limit
    rounding = TIMESTAMP_SLACK
    if clip:
        expected_end = picture[1]
        basis = "output video end (preview clip: -t cuts each stream at its own packet boundary)"
        early = late = CLIP_END_ALLOWANCE
        rounding = 0
        allowance = f"{ms(CLIP_END_ALLOWANCE)} either way, a fixed preview allowance"
    else:
        expected_end = source_end - origin + picture[0]
        basis = f"source audio end {source_end:.6f}s - video origin {origin:.6f}s"
        allowance = (f"{ms(early)} early, {ms(late)} late = {one}"
                     + (f" + 1 {codec.upper()} block of {ms(block / float(rate))} late" if block else "")
                     + f", each + {ms(rounding)} of container time rounding")
    d = span[1] - expected_end
    said = f"{abs(d):.6f}s {'late' if d >= 0 else 'early'} against the expected {expected_end:.6f}s"
    if d > late + rounding + 5e-7 or -d > early + rounding + 5e-7:
        errors.append(f"[ERROR] A/V duration verification failed: audio ends at {span[1]:.6f}s, {said} "
                      f"({basis}); limit {allowance}.")
    else:
        passed.append(f"A/V duration:  verified (audio ends at {span[1]:.6f}s, {said} = {basis}; limit {allowance})")
    return passed, errors


def fail_usage(message: str) -> int:
    print(f"[ERROR] {message}", file=sys.stderr)
    print("Try 'av_sync_check.py --help' for more information.", file=sys.stderr)
    return 2


def main(argv: list[str]) -> int:
    if argv[:1] in (["-h"], ["--help"]):
        print(USAGE)
        return 0
    if argv[:1] in (["-V"], ["--version"]):
        print(f"av_sync_check.py {__version__}")
        return 0
    origin = audio = None
    stream, genpts, clip, paths = 0, False, False, []
    args = list(argv)
    while args:
        a = args.pop(0)
        if a in ("--video-origin", "--audio", "--source-stream"):
            if not args:
                return fail_usage(f"{a} requires a value")
            value = args.pop(0)
            if a == "--video-origin":
                try:
                    origin = float(value)
                except ValueError:
                    origin = float("nan")
                if not origin == origin or origin in (float("inf"), float("-inf")):
                    return fail_usage(f"--video-origin is not a number of seconds: {value}")
            elif a == "--audio":
                if value not in ("encoded", "copied"):
                    return fail_usage(f"--audio is encoded or copied, not: {value}")
                audio = value
            else:
                if not value.isdigit():
                    return fail_usage(f"--source-stream is a stream number: {value}")
                stream = int(value)
        elif a == "--genpts":
            genpts = True
        elif a == "--clip":
            clip = True
        elif a == "--":
            paths += args
            args = []
        elif a.startswith("-"):
            return fail_usage(f"unknown option: {a}")
        else:
            paths.append(a)
    if len(paths) != 2:
        return fail_usage("expected OUTPUT and SOURCE")
    if origin is None or audio is None:
        return fail_usage("--video-origin and --audio are required")
    missing = [t for t in REQUIRED_TOOLS if shutil.which(t) is None]
    if missing:
        print(f"[ERROR] required tool not found: {', '.join(missing)}", file=sys.stderr)
        return 1
    passed, errors = check(paths[0], paths[1], origin, audio, stream, genpts, clip)
    for line in passed:
        print(line, flush=True)
    for line in errors:
        print(line, file=sys.stderr, flush=True)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
