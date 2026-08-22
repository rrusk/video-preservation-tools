#!/usr/bin/env python3
"""Compare the video and audio of two DV files where no frames are missing.

A derived DV and the capture it came from can differ in ways that are not loss:
a re-muxing trim repacks the audio into fresh DIF blocks and regenerates
timecode, so the bytes differ on every frame even where nothing was altered.
Comparing the decoded content instead separates "different bytes" from
"different recording".

Spans are chosen to contain no missing frame, so the two sides correspond frame
for frame and can be compared directly.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

__version__ = "1.0.0"

FRAME_BYTES_DEFAULT = 120000
BYTES_PER_STEREO_FRAME = 4          # 16-bit stereo
SAMPLE_RATE = 48000


def die(message):
    sys.exit(f"[ERROR] {message}")


def positive(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"must be 1 or greater, got {value}")
    return value


def non_negative(text):
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError(f"must be zero or greater, got {value}")
    return value


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="compare_dv_content.py",
        description="Compare decoded video and audio of two DV files across "
                    "spans containing no missing frame.",
        epilog="""\
Why spans rather than whole files
---------------------------------
Where a frame is missing the two files stop corresponding, and every later
frame is offset. Comparing across a gap would report a difference at every
subsequent frame and say nothing. Spans are therefore chosen between the gaps,
using the absence list from check_capture_alignment.py --exhaustive.

What a difference means
-----------------------
Video is compared as decoded frames: a difference is a real difference in
picture. Audio is compared as decoded PCM, and an offset is looked for before
concluding anything -- a re-muxing trim repacks audio into new DIF blocks and
can shift it against the picture, which leaves the samples bit-identical at a
lag. That lag is itself worth knowing: it is audio drift against the video.
""",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("audit", help="exhaustive audit JSON from check_capture_alignment.py")
    p.add_argument("--reference", required=True, metavar="FILE",
                   help="the complete raw .dv to compare the audit's DV against")
    p.add_argument("--reference-start", type=non_negative, default=0, metavar="N",
                   help="the capture frame --reference begins at (default: 0)")
    p.add_argument("--spans", type=positive, default=3, metavar="N",
                   help="how many drop-free spans to compare (default: 3)")
    p.add_argument("--span-frames", type=positive, default=1500, metavar="N",
                   help="frames per span (default: 1500, about 50 seconds)")
    p.add_argument("--max-lag-ms", type=positive, default=500, metavar="MS",
                   help="how far to search for an audio offset (default: 500)")
    p.add_argument("--json", action="store_true", help="emit results as JSON")
    p.add_argument("-V", "--version", action="version",
                   version=f"compare_dv_content.py {__version__}")
    return p.parse_args(argv)


def decode(path, stream, fmt, extra=()):
    cmd = ["ffmpeg", "-v", "error", "-i", path, "-map", stream, *extra, "-f", fmt, "-"]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        die(f"could not decode {stream} of {path}: "
            + r.stderr.decode(errors="replace").strip()[:200])
    return r.stdout


def cut(src, dst, frame_bytes, index, count):
    with open(src, "rb") as fh, open(dst, "wb") as out:
        fh.seek(index * frame_bytes)
        remaining = count * frame_bytes
        while remaining:
            chunk = fh.read(min(1 << 20, remaining))
            if not chunk:
                break
            out.write(chunk)
            remaining -= len(chunk)
        return (count * frame_bytes - remaining) // frame_bytes


def find_audio_lag(ref_pcm, other_pcm, max_lag_bytes):
    """Byte offset at which ref's audio appears in other, or None.

    The samples are either identical or they are not; no correlation is needed,
    so an exact search is used. The probe window must carry signal: a window of
    digital silence matches in countless places and would report a meaningless
    lag, so a constant window is rejected rather than trusted.
    """
    window = SAMPLE_RATE * BYTES_PER_STEREO_FRAME      # one second
    if len(ref_pcm) < window * 3 or len(other_pcm) < window:
        return None, "too little audio to compare"
    start = len(ref_pcm) // 2 - window // 2
    start -= start % BYTES_PER_STEREO_FRAME
    probe = ref_pcm[start:start + window]
    if len(set(probe)) <= 2:
        return None, "the probe window is silent, so no offset can be established"
    lo = max(0, start - max_lag_bytes)
    hi = min(len(other_pcm), start + window + max_lag_bytes)
    found = other_pcm.find(probe, lo, hi)
    if found < 0:
        return None, "the audio does not appear at any offset within the search range"
    # A repeating passage -- a loop, a tone, a held note -- matches in more than
    # one place, and the first match is then an arbitrary choice among them. A
    # silent window is only the most extreme case of this. Report the ambiguity
    # rather than a number that looks measured and is not.
    if other_pcm.find(probe, found + BYTES_PER_STEREO_FRAME, hi) >= 0:
        return None, ("the probe window recurs within the search range, so no "
                      "single offset can be established")
    return found - start, None


def compare_audio_at_lag(ref_pcm, other_pcm, lag):
    """Compare every complete stereo sample shared at *lag*.

    ``lag`` is the byte position in ``other_pcm`` at which byte zero of
    ``ref_pcm`` corresponds. Bytes outside the overlap are decoder/cut-edge
    material and are reported, but cannot be compared.
    """
    if lag >= 0:
        ref_start, other_start = 0, lag
    else:
        ref_start, other_start = -lag, 0
    overlap = min(len(ref_pcm) - ref_start, len(other_pcm) - other_start)
    overlap -= overlap % BYTES_PER_STEREO_FRAME
    if overlap <= 0:
        return False, 0
    return (ref_pcm[ref_start:ref_start + overlap]
            == other_pcm[other_start:other_start + overlap],
            overlap // BYTES_PER_STEREO_FRAME)


def main(argv=None):
    a = parse_args(argv)
    if shutil.which("ffmpeg") is None:
        die("ffmpeg is required, and was not found")
    try:
        with open(a.audit, encoding="utf-8") as fh:
            report = json.load(fh)
    except Exception as e:
        die(f"could not read {a.audit}: {e}")
    if isinstance(report, dict):
        report = [report]
    if not report:
        die(f"{a.audit} holds no audit entries")
    if len(report) > 1:
        die("this compares one pair; the audit holds several entries")
    entry = report[0]
    if entry.get("scan") != "exhaustive":
        die(f"{a.audit} is not an exhaustive scan, so its absence list is "
            "incomplete and a span cannot be known to be drop-free")

    dv_path = entry.get("dv", "")
    if not os.path.isfile(dv_path):
        die(f"the DV this report describes is not readable: {dv_path}")
    if not os.path.isfile(a.reference):
        die(f"reference not found: {a.reference}")
    frame_bytes = entry.get("frame_bytes") or FRAME_BYTES_DEFAULT
    absent = sorted({n for e in entry.get("events") or []
                     for n in (e.get("avi_frames_absent") or [])})

    ref_total = os.path.getsize(a.reference) // frame_bytes
    dv_total = os.path.getsize(dv_path) // frame_bytes
    span = a.span_frames

    # Spans spread across the reference, each shifted clear of any absence.
    spans = []
    for k in range(a.spans):
        c0 = a.reference_start + (ref_total * (k + 1)) // (a.spans + 1) - span // 2
        c0 = max(a.reference_start, c0)
        for _ in range(200):                       # nudge past any gap
            hit = [n for n in absent if c0 <= n < c0 + span]
            if not hit:
                break
            c0 = max(hit) + 1
        if [n for n in absent if c0 <= n < c0 + span]:
            continue
        ref_index = c0 - a.reference_start
        dv_index = ref_index - sum(1 for n in absent if a.reference_start <= n < c0)
        if (ref_index < 0 or dv_index < 0
                or ref_index + span > ref_total or dv_index + span > dv_total):
            continue
        spans.append((c0, ref_index, dv_index))
    if not spans:
        die("no drop-free span of the requested size fits in both files; try "
            "--span-frames with a smaller value")

    results = []
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        for c0, ref_index, dv_index in spans:
            r = os.path.join(tmp, "ref.dv")
            d = os.path.join(tmp, "dv.dv")
            got_r = cut(a.reference, r, frame_bytes, ref_index, span)
            got_d = cut(dv_path, d, frame_bytes, dv_index, span)
            if got_r != span or got_d != span:
                die(f"could not read {span} frames at capture {c0} from both files")

            v_ref = hashlib.sha256(decode(r, "0:v", "rawvideo",
                                          ("-pix_fmt", "yuv411p"))).hexdigest()
            v_dv = hashlib.sha256(decode(d, "0:v", "rawvideo",
                                         ("-pix_fmt", "yuv411p"))).hexdigest()
            a_ref = decode(r, "0:a", "s16le")
            a_dv = decode(d, "0:a", "s16le")

            video_same = v_ref == v_dv
            if a_ref == a_dv:
                lag, note = 0, None
            else:
                lag, note = find_audio_lag(
                    a_ref, a_dv,
                    a.max_lag_ms * SAMPLE_RATE * BYTES_PER_STEREO_FRAME // 1000)
            if lag is None:
                audio_same = False
                overlap_samples = 0
            else:
                audio_same, overlap_samples = compare_audio_at_lag(a_ref, a_dv, lag)
                if not audio_same:
                    note = ("a one-second probe established the offset, but the "
                            "remaining overlapping PCM samples differ")
            ok = ok and video_same and audio_same
            results.append({
                "capture_first_frame": c0, "frames": span,
                "reference_index": ref_index, "dv_index": dv_index,
                "video_identical": video_same,
                "audio_identical": audio_same,
                "audio_overlap_samples": overlap_samples,
                "audio_offset_samples": (lag // BYTES_PER_STEREO_FRAME) if lag is not None else None,
                "audio_offset_ms": (round(lag / BYTES_PER_STEREO_FRAME / SAMPLE_RATE * 1000, 2)
                                    if lag is not None else None),
                "note": note,
            })

    if a.json:
        print(json.dumps({"dv": dv_path, "reference": a.reference,
                          "reference_start": a.reference_start,
                          "spans": results, "all_identical": ok}, indent=2))
        return 0 if ok else 1

    print(f"  DV        : {dv_path}")
    print(f"  reference : {a.reference} (starts at capture frame {a.reference_start})")
    print(f"  absences  : {len(absent)}; spans chosen between them\n")
    for r in results:
        v = "identical" if r["video_identical"] else "DIFFERS"
        if not r["audio_identical"]:
            au = f"DIFFERS ({r['note']})"
        elif r["audio_offset_samples"] == 0:
            au = "identical, no offset"
        else:
            au = (f"identical, offset {r['audio_offset_ms']:+.2f} ms "
                  f"({r['audio_offset_samples']:+d} stereo frames)")
        print(f"  capture {r['capture_first_frame']}..{r['capture_first_frame'] + r['frames'] - 1}"
              f"  video {v}   audio {au}")
    print()
    if ok:
        print("  Video and audio are the same recording in every span compared.")
        print("  A non-zero audio offset is drift against the picture, not loss:")
        print("  the samples are bit-identical once shifted.")
    else:
        print("  At least one span differs in content. This is not explained by")
        print("  repacking or timecode, and is worth investigating.")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
