"""Decoded audio windows with the demuxer's timing, and conservative matching.

FFmpeg 4.4's audio_decode_frame uses av_rescale_delta: even with -copyts,
ashowinfo can report a continuous sample clock in place of packet timing.
Use packet positions to join decoded samples back to ffprobe's decoded frames.
No resampling, timestamp reset, or asynchronous sample correction is allowed.
"""
from __future__ import annotations

import json
import re
import subprocess
from fractions import Fraction

import numpy as np


def run(args):
    result = subprocess.run(args, capture_output=True)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace")[-3000:])
    return result


def probe(path):
    return json.loads(run(["ffprobe", "-v", "error", "-show_streams", "-show_format",
                           "-of", "json", str(path)]).stdout)


def audio_stream(info):
    streams = [s for s in info["streams"] if s["codec_type"] == "audio"]
    if len(streams) != 1:
        raise ValueError("exactly one audio stream is required")
    return streams[0]


class Window:
    def __init__(self, audio, pts, counts, rate, positions=None, sample_numbers=None):
        self.audio = np.asarray(audio, dtype=np.float64)
        self.pts = np.asarray(pts, dtype=np.float64)
        self.counts = np.asarray(counts, dtype=np.int64)
        self.starts = np.r_[0, np.cumsum(self.counts)]
        self.rate = rate
        self.positions = positions
        self.sample_numbers = sample_numbers
        if self.starts[-1] != len(audio) or not len(pts):
            raise ValueError("decoded frame/sample counts disagree")

    def times(self, indices):
        indices = np.asarray(indices)
        if np.any(indices < 0) or np.any(indices >= len(self.audio)):
            raise ValueError("sample outside decoded window")
        frames = np.searchsorted(self.starts, indices, side="right") - 1
        return self.pts[frames] + (indices - self.starts[frames]) / self.rate

    def index_at(self, seconds):
        frame = int(np.searchsorted(self.pts, seconds, side="right") - 1)
        if frame < 0:
            raise ValueError("requested time precedes decoded window")
        within = int(round((seconds - self.pts[frame]) * self.rate))
        if within < 0 or within >= self.counts[frame]:
            raise ValueError("requested time lies outside a decoded frame")
        return int(self.starts[frame] + within)

    def sample_number(self, index):
        if self.sample_numbers is None:
            return None
        frame = int(np.searchsorted(self.starts, index, side="right") - 1)
        return int(self.sample_numbers[frame] + index-self.starts[frame])


def decode_window(path, start, duration=20, info=None):
    """Seek near start; retain complete preroll frames and recover native PTS.

    The wider ffprobe interval accommodates different seek reference streams
    (ffmpeg seeks on video, ffprobe's selected audio may seek more closely).
    Decode preroll to warm the AAC overlap state before measuring the window.
    """
    stream = audio_stream(info or probe(path))
    rate = int(stream["sample_rate"])
    begin = max(0.0, start - 5)
    length = duration + 35
    raw = run(["ffmpeg", "-nostdin", "-hide_banner", "-copyts", "-noaccurate_seek",
               "-ss", f"{begin:.9f}", "-t", f"{length:.9f}", "-i", str(path),
               "-map", "0:a:0", "-vn", "-sn", "-dn", "-af",
               "aformat=sample_fmts=flt:channel_layouts=mono,ashowinfo",
               "-c:a", "pcm_f32le", "-f", "f32le", "-"])
    decoded = re.findall(r"pts:(-?\d+) pts_time:\S+ pos:(-?\d+).*?rate:(\d+) nb_samples:(\d+)",
                         raw.stderr.decode(errors="replace"))
    before = max(0.0, begin - 30)
    frames = json.loads(run(["ffprobe", "-v", "error", "-select_streams", "a:0",
                            "-read_intervals", f"{before:.9f}%+{length + 70:.9f}",
                            "-show_frames", "-show_entries",
                            "frame=pts,best_effort_timestamp,pkt_pos,nb_samples",
                            "-of", "json", str(path)]).stdout)["frames"]
    by_pos = {}
    for index, f in enumerate(frames):
        if f.get("pkt_pos") in (None, "N/A", "-1"):
            continue  # MPEG-PS decoder preroll can lack a packet position.
        pos = int(f["pkt_pos"])
        by_pos.setdefault(pos, []).append(index)
    tb = Fraction(stream["time_base"])
    pts, counts, positions = [], [], []
    discarded_prefix = 0
    cursor = None
    first_position = int(decoded[0][1]) if decoded else None
    for _, pos_text, decoded_rate, count_text in decoded:
        pos, count = int(pos_text), int(count_text)
        if int(decoded_rate) != rate:
            raise ValueError("sample rate changed in decoded window")
        if cursor is None:
            candidates = by_pos.get(pos, [])
            # A seek can enter a PES group part-way through. Start on the
            # next known group; retain subsequent unknown-position frames
            # by sequence and verify every later known position as an anchor.
            if not candidates or (pos == first_position and len(candidates) > 1):
                discarded_prefix += count
                continue
            cursor = candidates[0]
        if cursor >= len(frames):
            raise ValueError("decoded audio exceeds native frame metadata")
        f = frames[cursor]
        native_pos = f.get("pkt_pos")
        native_pos = -1 if native_pos in (None, "N/A") else int(native_pos)
        if pos != native_pos or count > int(f["nb_samples"]):
            raise ValueError(f"cannot associate decoded audio at byte {pos} with native timestamps")
        cursor += 1
        timestamp = int(f.get("pts", f["best_effort_timestamp"]))
        pts.append(float(timestamp * tb))
        counts.append(count)
        positions.append(pos)
    numbers = None
    if stream["codec_name"] == "aac" and stream.get("profile") == "LC":
        from mp4_timing import read_timing
        audio_tracks = [t for t in read_timing(path) if t["type"] == "audio"]
        if len(audio_tracks) != 1:
            raise ValueError("expected one MP4 audio timing table")
        track = audio_tracks[0]
        packet_pts = track["pts"]
        if np.any(np.diff(packet_pts) <= 0):
            raise ValueError("AAC timestamps do not strictly increase")
        # The edit list discards the encoder's leading samples. A positive
        # empty edit delays playback but does not discard/insert PCM samples.
        skip = round(track["media_start"] * rate / track["timescale"])
        indices = np.searchsorted(packet_pts, np.asarray(pts)-.25/rate)
        if np.any(indices >= len(packet_pts)) or np.any(np.abs(packet_pts[indices]-pts) > .5/rate):
            raise ValueError("decoded AAC timestamps disagree with MP4 timing table")
        if any(n != 1024 for n in counts[:-1]) or counts[-1] > 1024:
            raise ValueError("AAC frame does not use the supported 1024-sample block size")
        numbers = indices*1024-skip
    return Window(np.frombuffer(raw.stdout, dtype="<f4")[discarded_prefix:],
                  pts, counts, rate, positions, numbers)


def correlate(reference, candidate, search_samples):
    """Lag of candidate samples against reference; competing peaks are retained."""
    a = np.asarray(reference, dtype=np.float64)
    b = np.asarray(candidate, dtype=np.float64)
    a = a - a.mean()
    b = b - b.mean()
    n = min(len(a), len(b))
    if n <= 2 * search_samples:
        raise ValueError("audio window is too short for the search")
    a, b = a[:n], b[:n]
    size = 1 << (2 * n - 1).bit_length()
    corr = np.fft.irfft(np.fft.rfft(b, size) * np.conj(np.fft.rfft(a, size)), size)
    lags = np.arange(-search_samples, search_samples + 1)
    vals = corr[lags % size]
    # Normalize each lag over the actual overlap, including its own mean.
    lo_a, hi_a = np.maximum(0, -lags), np.minimum(n, n - lags)
    lo_b, hi_b = lo_a + lags, hi_a + lags
    sa, sb = np.r_[0., np.cumsum(a)], np.r_[0., np.cumsum(b)]
    aa, bb = np.r_[0., np.cumsum(a*a)], np.r_[0., np.cumsum(b*b)]
    overlap = hi_a - lo_a
    asum, bsum = sa[hi_a] - sa[lo_a], sb[hi_b] - sb[lo_b]
    numerator = vals - asum * bsum / overlap
    energy = np.sqrt(np.maximum(0, (aa[hi_a]-aa[lo_a]-asum**2/overlap)
                                 * (bb[hi_b]-bb[lo_b]-bsum**2/overlap)))
    normalized = np.divide(numerator, energy, out=np.zeros_like(vals), where=energy > 1e-15)
    best = int(np.argmax(normalized))
    lag = int(lags[best])
    # Ignore the central lobe, but retain repeated syllables/tones as rivals.
    rivals = np.abs(lags - lag) > 48
    rival = float(normalized[rivals].max()) if np.any(rivals) else 0.
    rms = float(np.sqrt(np.mean(a*a)))
    peak = float(normalized[best])
    clear = peak >= .85 and peak-rival >= .05 and rms >= 1e-4 and abs(lag) < search_samples
    return {"lag_samples": lag, "correlation": peak, "rival_correlation": rival,
            "source_rms": rms, "conclusive": bool(clear)}


def measure(reference, candidate, start, duration=20, search_seconds=2, shared_with=()):
    """Place `candidate`'s sound against `reference`'s from `start`.

    `shared_with`: other windows measured against the same reference whose
    sample numbers will be compared with this one's. The effective start
    clears their first timestamps too, so every such measurement anchors on
    the same reference sample.
    """
    if reference.rate != candidate.rate:
        raise ValueError("native sample rates differ; sample-exact matching requires equal rates")
    rate = reference.rate
    # Identical nominal origins limit the correlation search; each sample's
    # final placement still comes from its own decoded frame's native PTS.
    effective_start = max(start, float(reference.pts[0]), float(candidate.pts[0]),
                          *(float(w.pts[0]) for w in shared_with))
    ri, ci = reference.index_at(effective_start), candidate.index_at(effective_start)
    count = int(round(duration * rate))
    a, b = reference.audio[ri:ri+count], candidate.audio[ci:ci+count]
    if min(len(a), len(b)) != count:
        raise ValueError("incomplete programme window")
    result = correlate(a, b, int(search_seconds * rate))
    lag = result["lag_samples"]
    # Evaluate placement at every source frame boundary in the overlap.
    indices = reference.starts[:-1]
    indices = indices[(indices >= ri + max(0, -lag)) & (indices < ri + count - max(0, lag))]
    matched = ci + indices - ri + lag
    delta = (candidate.times(matched) - reference.times(indices)) * rate
    result.update({"start_seconds": start, "effective_start_seconds": effective_start,
                   "duration_seconds": duration, "sample_rate": rate,
                   "placement_samples_median": float(np.median(delta)),
                   "placement_samples_min": float(np.min(delta)),
                   "placement_samples_max": float(np.max(delta)),
                   "placements_measured": len(delta)})
    result["copy_sample_number_at_source_anchor"] = candidate.sample_number(ci + count//2 + lag)
    result["source_anchor_local_sample"] = ri + count//2
    return result


def interlaced_picture(path):
    """Use a decoded frame: raw DV often has no stream field_order property."""
    result = json.loads(run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                             "-read_intervals", "%+#1", "-show_frames", "-show_entries",
                             "frame=interlaced_frame", "-of", "json", str(path)]).stdout)
    if not result.get("frames") or "interlaced_frame" not in result["frames"][0]:
        raise ValueError("cannot establish scan type from a decoded picture")
    return bool(result["frames"][0]["interlaced_frame"])


def decode_pictures(path, start, duration, deinterlace=False):
    """Small pictures and exact showinfo integer PTS (pts_time is rounded)."""
    filters = (["bwdif=mode=send_field:parity=auto:deint=all"] if deinterlace else [])
    filters += ["scale=64:48:flags=area", "format=gray", "showinfo"]
    result = run(["ffmpeg", "-nostdin", "-hide_banner", "-threads", "2", "-copyts",
                  "-ss", f"{start:.9f}", "-t", f"{duration:.9f}", "-i", str(path),
                  "-map", "0:v:0", "-an", "-sn", "-dn", "-vf", ",".join(filters),
                  "-vsync", "0", "-threads", "2", "-pix_fmt", "gray", "-f", "rawvideo", "-"])
    log = result.stderr.decode(errors="replace")
    timebase = re.search(r"config in time_base:\s*(\d+/\d+)", log)
    stamps = re.findall(r"\bn:\s*\d+ pts:\s*(-?\d+)", log)
    if timebase is None:
        raise ValueError("no exact decoded video time base")
    pixels = np.frombuffer(result.stdout, dtype=np.uint8).reshape(-1, 48, 64)
    if len(pixels) != len(stamps):
        raise ValueError("decoded picture/timestamp counts disagree")
    pts = np.array([int(s)*float(Fraction(timebase[1])) for s in stamps])
    # Ignore the tape head-switching/mask and borders, which processing may alter.
    values = pixels[:, 4:-4, 4:-4].reshape(len(pixels), -1).astype(np.float64)
    values -= values.mean(axis=1, keepdims=True)
    norms = np.linalg.norm(values, axis=1, keepdims=True)
    values = np.divide(values, norms, out=np.zeros_like(values), where=norms > 0)
    return pts, values


def picture_match(source, candidate, search_seconds=.25):
    """Match moving, distinguishable pictures; a still shot cannot prove timing."""
    sp, sv = source
    cp, cv = candidate
    rows = []
    for pts, vector in zip(sp, sv):
        near = np.flatnonzero(abs(cp-pts) <= search_seconds)
        if len(near) < 2:
            continue
        scores = np.einsum("ij,j->i", cv[near], vector, optimize=False)
        order = np.argsort(scores)
        best, next_best = order[-1], order[-2]
        if scores[best] < .98 or scores[best]-scores[next_best] < .0005:
            continue
        j = near[best]
        rows.append({"source_seconds": float(pts), "copy_seconds": float(cp[j]),
                     "shift_seconds": float(cp[j]-pts), "similarity": float(scores[best]),
                     "margin": float(scores[best]-scores[next_best])})
    if not rows:
        return {"conclusive": False, "matches": [], "reason": "no distinguishable moving pictures"}
    shifts = np.array([r["shift_seconds"] for r in rows])
    median = float(np.median(shifts))
    consistent = abs(shifts-median) < .001
    coverage = max(r["source_seconds"] for r in rows)-min(r["source_seconds"] for r in rows)
    clear = len(rows) >= 12 and consistent.mean() >= .9 and coverage >= (sp[-1]-sp[0])*.5
    return {"conclusive": bool(clear), "shift_seconds_median": median,
            "shift_seconds_min": float(shifts.min()), "shift_seconds_max": float(shifts.max()),
            "matched_pictures": len(rows), "consistent_fraction": float(consistent.mean()),
            "coverage_seconds": coverage, "matches": rows}
