#!/usr/bin/env python3
"""How far a DV capture's audio would drift from its picture if it were played
as one continuous stream -- as a DV2 AVI's separate PCM track is.

Consumer DV usually records "unlocked" audio: the audio clock is not tied to
the picture, so frames carry slightly different numbers of samples (1601 or
1602 at 48 kHz NTSC, now and then a few more or fewer). Inside the DV each
frame's samples play with its own picture, so nothing drifts. A PCM track
written from them -- dvgrab's type-2 AVI, an editor's audio export -- keeps
the samples and loses the frames they belonged to, and is played at its
nominal rate from the start. Wherever the frames carried fewer samples than
the nominal rate needs, it runs ahead of the picture; where more, behind.

Each frame's count is in its AAUX source pack (0x50): a minimum for the system
and sampling rate plus the pack's AF_SIZE field. The offset of a continuous
track from the picture at frame n is

    offset(n) = n * frame_duration - (samples in frames 0..n-1) / rate

Positive: the sound comes before its picture. Measured on a Hi8 transfer
through a Sony DCR-TRV330: +163 ms per hour, +300 ms by 1:50.

Nothing is decoded; only the AAUX packs are read. A raw DV file is read
directly; any other container is read through ffmpeg's data muxer.
"""
from __future__ import annotations

import json
import shutil
from fractions import Fraction
import subprocess
import sys

__version__ = "1.0.0"

DIF, BLOCKS = 80, 150
SEQ_BYTES = DIF * BLOCKS
AUDIO_BLOCKS = tuple(6 + 16 * n for n in range(9))
RATES = {0: 48000, 1: 44100, 2: 32000}
MINIMUM = {(60, 48000): 1580, (60, 44100): 1452, (60, 32000): 1053,
           (50, 48000): 1896, (50, 44100): 1742, (50, 32000): 1264}
FRAME_SECONDS = {60: Fraction(1001, 30000), 50: Fraction(1, 25)}
ODD = 25                          # samples from nominal that no clock drift explains
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")   # for a DV stream inside a container

USAGE = """Usage:
  dv_audio_drift.py [--json] [--] FILE...
  dv_audio_drift.py --compare COPY --output-dir DIR [OPTIONS] DV

Description:
  Report how far each DV capture's audio would drift from its picture if it
  were played as one continuous stream, as a DV2 AVI's separate PCM track is.
  Each frame's own sample count is read from its AAUX source pack; nothing is
  decoded. Audio inside the DV plays frame by frame and does not drift.

Options:
  --json         Write one JSON object per file instead of text.
  --compare COPY Compare source sample positions with an AAC/MP4 copy's native
                 packet times and every output picture (requires numpy).
  --output-dir DIR  New directory for comparison JSON, TSV and source index.
  --index FILE   Reuse a source index written by a previous comparison.
  --leading-video-frames N  Explicit leading output pictures (default: 0).
  --content-delay-samples N  Extra decoded samples before DV sample zero,
                 beyond samples discarded by the MP4 edit list (default: 0).
  -h, --help     Show this help and exit.
  -V, --version  Show the version and exit.

Output:
  Whether the audio keeps to the picture (within two samples) or drifts,
  the mean samples per frame against the nominal count, and the offset of a
  continuous track from the picture: at every hour, at the end, and its
  largest. Positive: the sound comes early.

Exit status:
  0  every file was read
  1  a file could not be read: not DV, truncated, or a frame without an AAUX
     source pack (its audio duration is unknown)
  2  usage error

Dependencies:
  python3; ffmpeg for any file that is not raw DV"""


def sample_index(path):
    """Frame counts for a constant-system, constant-rate DV; no sample decoding."""
    import numpy as np
    counts, mode = [], None
    for frame, size in frames_of(str(path)):
        pack = source_pack(frame, size // SEQ_BYTES)
        if pack is None:
            raise ValueError(f"frame {len(counts)} has no AAUX source pack")
        n, rate, system = pack
        if mode is None:
            mode = (rate, system)
        if mode != (rate, system):
            raise ValueError("comparison requires a constant DV system and sample rate")
        counts.append(n)
    if not counts:
        raise ValueError("no DV frames")
    return np.asarray(counts, dtype=np.int32), mode[0], mode[1]


def compare_timing(counts, rate, system, tracks, leading=0, content_delay=0, per_frame=2):
    """Place each field's source samples and matching picture on the copy timeline.

    Conditional on sample order and on `per_frame` pictures to each DV frame.
    AAC-LC blocks decode 1024 samples regardless of stts duration; an audio
    table with "packet_samples" (PCM) gives each packet's own number. Edit-list
    priming is accounted for once, and positive empty edits remain in PTS.
    """
    import numpy as np
    audio = [t for t in tracks if t["type"] == "audio"]
    video = [t for t in tracks if t["type"] == "video"]
    if len(audio) != 1 or len(video) != 1:
        raise ValueError("comparison needs one AAC audio and one video timing table")
    audio, video = audio[0], video[0]
    if np.any(np.diff(audio["pts"]) <= 0):
        raise ValueError("AAC timestamps must strictly increase")
    pictures = np.sort(video["pts"])
    if video.get("edit_duration") is not None:
        begin = float(video["edit_offset"])+video["media_start"]/video["timescale"]
        end = begin+float(video["edit_duration"])
        if np.any(pictures < begin-.5/video["timescale"]) or np.any(pictures >= end+.5/video["timescale"]):
            raise ValueError("video edit hides pictures; correspondence is not established")
    if leading < 0 or len(pictures) != per_frame*len(counts)+leading:
        raise ValueError(f"picture count {len(pictures)} does not support the specified "
                         f"{per_frame}:1 correspondence plus {leading} leading pictures")
    cumulative = np.r_[0, np.cumsum(counts, dtype=np.int64)]
    samples = np.repeat(cumulative[:-1], per_frame)
    if per_frame == 2:
        samples[1::2] += counts//2
    skip = round(audio["media_start"] * rate / audio["timescale"])
    if skip < 0 or skip > 1024:
        raise ValueError("AAC media edit discards more than one priming block")
    raw = samples + content_delay + skip
    if "packet_samples" in audio:
        starts = np.r_[0, np.cumsum(audio["packet_samples"])]
        packets = np.searchsorted(starts, raw, side="right")-1
        within = raw-starts[packets]
    else:
        packets, within = np.divmod(raw, 1024)
    if np.any(packets < 0) or np.any(packets >= len(audio["pts"])):
        raise ValueError("source samples exceed the copy's AAC sample coverage")
    at = audio["pts"][packets] + within/rate
    if audio.get("edit_duration") is not None:
        begin = float(audio["edit_offset"])+audio["media_start"]/audio["timescale"]
        end = begin+float(audio["edit_duration"])
        if np.any(at < begin-.5/rate) or np.any(at >= end+.5/rate):
            raise ValueError("required source samples lie outside the audio's visible edit")
    picture = pictures[leading:]
    # The selected integer sample need not land exactly on the second field.
    # Subtract that same sample-to-field phase in the DV reference; otherwise
    # rounding half a frame's sample count is misreported as added error.
    phase = np.zeros(len(samples))
    if per_frame == 2:
        phase[1::2] = (counts//2)/rate-float(FRAME_SECONDS[system])/2
    error = (at-picture-phase)*1000
    return {"source_sample": samples, "audio_packet": packets, "audio_seconds": at,
            "picture_seconds": picture, "added_error_ms": error,
            "dv_seconds": np.arange(len(samples))*float(FRAME_SECONDS[system])/per_frame,
            "sample_precision_ms": 1000*(1/rate+1/audio["timescale"]+1/video["timescale"]),
            "picture_interval_ms": 1000*float(FRAME_SECONDS[system])/per_frame}


def mapped_timing(counts, rate, system, tracks, picture_map, content_delay=0):
    """Timing with an explicit output-picture -> DV-field correspondence.

    -1 denotes a picture with no established DV correspondence, such as a
    leading duplicate. Missing source pictures and audio coverage are counted,
    not interpolated. A map is evidence supplied by the caller, not a match
    inferred from timestamp proximity. Positive error means audio late.
    """
    import numpy as np
    audio = [t for t in tracks if t["type"] == "audio"]
    video = [t for t in tracks if t["type"] == "video"]
    if len(audio) != 1 or len(video) != 1:
        raise ValueError("one audio and one video timing table required")
    audio, video = audio[0], video[0]
    pictures = np.sort(video["pts"])
    mapping = np.asarray(picture_map)
    if mapping.ndim != 1 or len(mapping) != len(pictures) or mapping.dtype.kind not in "iu":
        raise ValueError("picture map must contain one integer DV field per output picture")
    if np.any(mapping < -1) or np.any(mapping >= 2*len(counts)):
        raise ValueError("picture map refers outside the DV")
    if np.any(np.diff(audio["pts"]) <= 0):
        raise ValueError("AAC timestamps must strictly increase")
    known = mapping >= 0
    samples = np.full(len(mapping), -1, dtype=np.int64)
    cumulative = np.r_[0, np.cumsum(counts, dtype=np.int64)]
    fields = mapping[known]
    samples[known] = cumulative[fields//2] + (fields%2)*(counts[fields//2]//2)
    skip = round(audio["media_start"]*rate/audio["timescale"])
    raw = samples+content_delay+skip
    packets, within = np.divmod(raw, 1024)
    covered = known & (packets >= 0) & (packets < len(audio["pts"]))
    at = np.full(len(mapping), np.nan)
    at[covered] = audio["pts"][packets[covered]]+within[covered]/rate
    if audio.get("edit_duration") is not None:
        begin = float(audio["edit_offset"])+audio["media_start"]/audio["timescale"]
        end = begin+float(audio["edit_duration"])
        covered &= (at >= begin-.5/rate) & (at < end+.5/rate)
    if video.get("edit_duration") is not None:
        begin = float(video["edit_offset"])+video["media_start"]/video["timescale"]
        end = begin+float(video["edit_duration"])
        covered &= (pictures >= begin-.5/video["timescale"]) & (pictures < end+.5/video["timescale"])
    at[~covered] = np.nan
    source_time = np.full(len(mapping), np.nan)
    source_time[known] = mapping[known]*float(FRAME_SECONDS[system])/2
    phase = np.zeros(len(mapping))
    phase[known] = (fields%2)*((counts[fields//2]//2)/rate-float(FRAME_SECONDS[system])/2)
    return {"source_field": mapping, "source_sample": samples, "audio_packet": packets,
            "audio_seconds": at, "picture_seconds": pictures,
            "added_error_ms": (at-pictures-phase)*1000, "dv_seconds": source_time,
            "source_audio_phase_ms": phase*1000,
            "valid": covered, "unmapped_pictures": int((~known).sum()),
            "pictures_without_audio_coverage": int((known & ~covered).sum()),
            "dv_fields_without_picture": int(2*len(counts)-len(np.unique(mapping[known]))),
            "sample_precision_ms": 1000*(1/rate+1/audio["timescale"]+1/video["timescale"]),
            "picture_interval_ms": 1000*float(FRAME_SECONDS[system])/2}


def comparison_main(argv):
    import argparse
    from pathlib import Path
    import numpy as np
    from mp4_timing import read_timing
    from audio_sync import probe, audio_stream
    parser = argparse.ArgumentParser(description="Compare DV sample positions with a field-rate AAC/MP4 copy.")
    parser.add_argument("dv", type=Path)
    parser.add_argument("--compare", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--index", type=Path)
    parser.add_argument("--leading-video-frames", type=int, default=0)
    parser.add_argument("--content-delay-samples", type=int, default=0)
    args = parser.parse_args(argv)
    if args.output_dir.exists():
        parser.error(f"output directory already exists: {args.output_dir}")
    try:
        stream = audio_stream(probe(args.compare))
        if stream["codec_name"] != "aac" or stream.get("profile") != "LC":
            raise ValueError("comparison currently supports AAC-LC only")
        stat = args.dv.stat()
        fingerprint = (str(args.dv.resolve()), stat.st_size, stat.st_mtime_ns)
        if args.index:
            with np.load(args.index, allow_pickle=False) as cached:
                old = (str(cached["path"]), int(cached["size"]), int(cached["mtime_ns"]))
                if old != fingerprint:
                    raise ValueError("source index belongs to a different/changed DV")
                counts, rate, system = cached["counts"], int(cached["rate"]), int(cached["system"])
        else:
            print("Reading each DV frame's AAUX sample count...", file=sys.stderr, flush=True)
            counts, rate, system = sample_index(args.dv)
        if int(stream["sample_rate"]) != rate:
            raise ValueError("copy and DV sample rates differ")
        timeline = compare_timing(counts, rate, system, read_timing(args.compare),
                                  args.leading_video_frames, args.content_delay_samples)
        args.output_dir.mkdir(parents=True)
        np.savez_compressed(args.output_dir/"source_index.npz", path=fingerprint[0],
                            size=fingerprint[1], mtime_ns=fingerprint[2], counts=counts,
                            rate=rate, system=system)
        errors = timeline["added_error_ms"]
        precision = timeline["sample_precision_ms"]
        interval = timeline["picture_interval_ms"]
        report = {"tool": f"dv_audio_drift.py {__version__}", "reference": str(args.dv),
                  "copy": str(args.compare), "dv_frames": len(counts), "output_pictures": len(errors),
                  "sample_rate": rate, "content_delay_samples": args.content_delay_samples,
                  "leading_video_frames": args.leading_video_frames,
                  "assumptions": ["source samples retained in order", "1024 decoded samples per AAC packet",
                                  "two output pictures per DV frame",
                                  "specified leading pictures are the only picture correspondence change"],
                  "sign": "positive means sound later than its matching picture, relative to DV",
                  "sample_timestamp_precision_ms": precision,
                  "picture_correspondence_verified": False,
                  "target_picture_ms": interval,
                  "median_error_ms": float(np.median(errors)), "min_error_ms": float(errors.min()),
                  "max_error_ms": float(errors.max()), "worst_at_dv_seconds": float(timeline["dv_seconds"][np.argmax(abs(errors))]),
                  "pictures_outside_target": int((abs(errors) > interval).sum()),
                  "pictures_outside_target_including_precision": int((abs(errors)+precision > interval).sum())}
        with (args.output_dir/"frames.tsv").open("x") as out:
            out.write("output_picture\tdv_frame\tfield\tdv_seconds\tsource_sample\taac_packet\taudio_seconds\tpicture_seconds\tadded_error_ms\n")
            for i in range(len(errors)):
                out.write(f"{i+args.leading_video_frames}\t{i//2}\t{i%2}\t{timeline['dv_seconds'][i]:.9f}\t"
                          f"{timeline['source_sample'][i]}\t{timeline['audio_packet'][i]}\t"
                          f"{timeline['audio_seconds'][i]:.9f}\t{timeline['picture_seconds'][i]:.9f}\t{errors[i]:.6f}\n")
        (args.output_dir/"summary.json").write_text(json.dumps(report, indent=2)+"\n")
        print(json.dumps(report, indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, KeyError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


def source_pack(frame, seqs):
    """(samples, rate, system) from the frame's AAUX source packs, or None when
    it has none. The packs of one frame agree; the majority is taken if not.
    The pack's locked-mode flag is not used: FFmpeg sets the same bit for
    audio that keeps exactly to the picture as a camcorder does for audio that
    drifts, so what the counts do is reported instead."""
    seen = []
    for s in range(seqs):
        for blk in AUDIO_BLOCKS:
            at = s * SEQ_BYTES + blk * DIF + 3
            if frame[at] != 0x50:
                continue
            rate = RATES.get((frame[at + 4] >> 3) & 7)
            system = 50 if frame[at + 3] & 0x20 else 60
            if rate is None:
                continue
            seen.append((MINIMUM[(system, rate)] + (frame[at + 1] & 0x3F), rate, system))
    return max(set(seen), key=seen.count) if seen else None


def is_dv_frame(frame):
    """Whether the frame starts with a DV header DIF block (section type 0,
    sequence 0, block 0): anything else is not DV, whatever the container says."""
    return len(frame) >= 4 and frame[0] == 0x1F and frame[1] & 0x0F == 0x07 and frame[2] == 0


def frames_of(path):
    """Yield raw DV frames, and the frame size, from a raw DV file or through
    ffmpeg. A container must hold dvvideo; every frame must start with a DV
    header; a partial final frame makes the file unreadable."""
    with open(path, "rb") as fh:
        head = fh.read(4)
    if is_dv_frame(head):
        size = 144000 if head[3] & 0x80 else 120000
        with open(path, "rb", buffering=64 << 20) as fh:
            index = 0
            while frame := fh.read(size):
                if len(frame) < size:
                    raise RuntimeError(f"truncated: {len(frame)} bytes after frame {index - 1}, "
                                       f"not a whole {size}-byte frame")
                if not is_dv_frame(frame):
                    raise RuntimeError(f"frame {index} does not start with a DV header")
                yield frame, size
                index += 1
        return
    for tool in REQUIRED_TOOLS:
        if shutil.which(tool) is None:
            raise RuntimeError(f"{tool} is required to read a DV stream inside a container")
    codec = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=codec_name", "-of", "default=nw=1:nk=1", path],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
    if codec != "dvvideo":
        raise RuntimeError(f"not a DV stream (video codec '{codec or 'unknown'}', expected 'dvvideo')")
    proc = subprocess.Popen(["ffmpeg", "-v", "fatal", "-nostdin", "-i", path, "-map", "0:v:0", "-c:v", "copy",
                             "-an", "-f", "data", "-"], stdout=subprocess.PIPE, bufsize=64 << 20)
    finished = False
    try:
        first = proc.stdout.read(4)
        if not is_dv_frame(first):
            raise RuntimeError("the stream does not start with a DV header")
        size = 144000 if first[3] & 0x80 else 120000
        frame = first + proc.stdout.read(size - 4)
        index = 0
        while frame:
            if len(frame) < size:
                raise RuntimeError(f"truncated: {len(frame)} bytes after frame {index - 1}")
            if not is_dv_frame(frame):
                raise RuntimeError(f"frame {index} does not start with a DV header")
            yield frame, size
            index += 1
            frame = proc.stdout.read(size)
        finished = True
    finally:
        proc.stdout.close()
        status = proc.wait()
        if finished and status != 0:
            raise RuntimeError(f"ffmpeg exited {status} while reading")


def hms(secs):
    sign, secs = ("-", -secs) if secs < 0 else ("", secs)
    return f"{sign}{int(secs // 3600)}:{int(secs % 3600 // 60):02d}:{secs % 60:06.3f}"


def drift(path):
    """The drift of a continuous track from the picture, for one file. Each
    frame counts its own duration and its own samples at its own rate, so a
    change of rate or system within the file is followed exactly. A frame with
    no AAUX source pack has an unknown audio duration: the file is not measured."""
    total = samples = 0
    # Kept exact: frames per system and samples per rate are integers, so
    # counts that keep to the picture give an offset of exactly zero.
    frames_by_system, samples_by_rate = {}, {}
    offset_ms = worst = 0.0
    worst_at = 0.0
    hourly, odd, missing = [], [], []
    rates, next_hour = set(), 3600.0
    for frame, size in frames_of(path):
        pack = source_pack(frame, size // SEQ_BYTES)
        if pack is None:
            missing.append(total)
            total += 1
            continue
        n, rate, system = pack
        rates.add(rate)
        if abs(n - rate * FRAME_SECONDS[system]) > ODD:
            odd.append((total, n))
        total += 1
        samples += n
        frames_by_system[system] = frames_by_system.get(system, 0) + 1
        samples_by_rate[rate] = samples_by_rate.get(rate, 0) + n
        picture = float(sum(k * FRAME_SECONDS[sy] for sy, k in frames_by_system.items()))
        offset_ms = float(sum(k * FRAME_SECONDS[sy] for sy, k in frames_by_system.items())
                          - sum(Fraction(k, r) for r, k in samples_by_rate.items())) * 1000
        if abs(offset_ms) > abs(worst):
            worst, worst_at = offset_ms, picture
        if picture >= next_hour:
            hourly.append((picture, offset_ms))
            next_hour += 3600.0
    if missing:
        return {"file": path, "frames": total, "error": f"{len(missing)} frame(s) without an AAUX source pack "
                f"(first: {', '.join(map(str, missing[:10]))}), so the audio duration is unknown"}
    if not total:
        return {"file": path, "frames": 0, "error": "no DV frames"}
    rate = max(rates)
    return {"file": path, "frames": total, "rate": rate, "rates_seen": sorted(rates),
            "mean_samples": samples / total, "nominal_samples": rate * picture / total,
            "odd_frames": len(odd), "odd_first": odd[:20],
            "offset_end_ms": offset_ms, "offset_per_hour_ms": offset_ms / picture * 3600 if picture else 0.0,
            "offset_largest_ms": worst, "offset_largest_at": worst_at,
            "offset_hourly": hourly, "seconds": picture}


def report(r):
    if r.get("error"):
        return f"  {r['error']} ({r['frames']} frames)"
    # Counts that keep to the picture (1600, 1602, 1602, 1602, 1602 at 48 kHz
    # NTSC) never stray more than a sample or two from it.
    keeps = abs(r["offset_largest_ms"]) < 1000 * 2 / r["rate"]
    mode = "keeps to the picture" if keeps else "drifts from the picture"
    lines = [f"  audio: {r['rate']} Hz, {mode}; {r['frames']} frames, mean {r['mean_samples']:.2f} samples "
             f"per frame against {r['nominal_samples']:.2f} nominal",
             f"  a continuous track against the picture: {r['offset_end_ms']:+.1f} ms at the end "
             f"({hms(r['seconds'])}), {r['offset_per_hour_ms']:+.1f} ms per hour; largest "
             f"{r['offset_largest_ms']:+.1f} ms at {hms(r['offset_largest_at'])}"]
    if r["offset_hourly"]:
        lines.append("  by the hour: " + ", ".join(f"{hms(t)} {o:+.1f} ms" for t, o in r["offset_hourly"]))
    if r["odd_frames"]:
        lines.append(f"  {r['odd_frames']} frame(s) more than {ODD} samples from nominal: a jump, not drift; "
                     + ", ".join(f"frame {f} ({n})" for f, n in r["odd_first"])
                     + (" ..." if r["odd_frames"] > len(r["odd_first"]) else ""))
    if len(r["rates_seen"]) > 1:
        lines.append(f"  sampling rates change within the file: {', '.join(map(str, r['rates_seen']))} Hz; "
                     "each frame is measured at its own rate")
    return "\n".join(lines)


def main(argv):
    if "--compare" in argv:
        return comparison_main(argv)
    if argv[:1] in (["-h"], ["--help"]):
        print(USAGE)
        return 0
    if argv[:1] in (["-V"], ["--version"]):
        print(f"dv_audio_drift.py {__version__}")
        return 0
    as_json = argv[:1] == ["--json"]
    paths = argv[1:] if as_json else argv
    literal = []
    if "--" in paths:                           # everything after "--" is a file, whatever its name
        at = paths.index("--")
        paths, literal = paths[:at], paths[at + 1:]
    for p in paths:
        if p.startswith("-"):
            print(f"[ERROR] unknown option: {p}", file=sys.stderr)
            print("Try 'dv_audio_drift.py --help' for more information.", file=sys.stderr)
            return 2
    paths = paths + literal
    if not paths:
        print(USAGE, file=sys.stderr)
        return 2
    status = 0
    for path in paths:
        try:
            r = drift(path)
        except (OSError, RuntimeError) as exc:
            r = {"file": path, "frames": 0, "error": str(exc)}
        status |= bool(r.get("error"))
        print(json.dumps(r) if as_json else f"{path}\n{report(r)}", flush=True)
    return 1 if status else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
