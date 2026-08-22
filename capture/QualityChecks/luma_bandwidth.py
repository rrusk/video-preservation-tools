#!/usr/bin/env python3
"""Estimate the luma bandwidth recorded on an analog tape from its capture.

Hi8 and Video8 use the same cassette and the same camcorder transport, so a
capture carries no flag saying which mode was recorded. What separates them is
the luma FM channel: Video8 resolves to roughly 3 MHz, Hi8 to roughly 5 MHz.
That difference survives capture and is measurable in the horizontal spectrum
of the decoded picture.

Reading the spectrum naively does not work. Every scene already has a falling
spectrum of its own -- roughly a power law -- and soft focus, motion blur or a
flat subject all push energy out of the high bands. Measuring the absolute
level at some frequency therefore measures the footage, not the format, and
will call a gently shot Hi8 tape "Video8". Two things address that here:

  * Only the sharpest frames are kept, and a high percentile across picture
    lines is taken, so the estimate reflects what the tape recorded where the
    scene actually had detail to record.
  * The rolloff is located as a departure from the scene's own fitted power
    law, not as an absolute level.

The verdict is then read against the clip's own high-frequency noise shelf --
the flat plateau a capture settles onto once no recorded detail remains --
rather than against any absolute level. A ~3 MHz format has only noise in both
the 3.5-4.5 MHz diagnostic band and the shelf above it, so the difference
collapses; a ~5 MHz format still carries detail in the diagnostic band and the
difference opens up. Reading it this way makes the result independent of how
noisy the tape was and of where the capture codec stops.

What this does and does not establish: it characterizes the recording, not the
cassette. It cannot tell you whether the tape stock was Hi8 or MP -- only
whether the machine was recording in Hi8 mode when this footage was shot.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys

try:
    import numpy as np
except ImportError:                                     # pragma: no cover
    sys.exit("[ERROR] numpy is required; install it with: pip install numpy")

__version__ = "1.0.0"

# ITU-R BT.601 samples luma at 13.5 MHz for both 525- and 625-line video, so
# the usable spectrum runs to 6.75 MHz regardless of frame height.
BT601_LUMA_RATE_HZ = 13.5e6

# Columns dropped from each side before analysis. The extreme edges carry
# blanking, head-switching disturbance and capture-card ringing, all of which
# are broadband and would inflate the high bands.
EDGE_COLUMNS = 16

# Band used as the 0 dB reference: above DC and any shading drift, and below
# the point where either recording mode is still limiting.
REF_BAND_MHZ = (0.3, 1.0)

# Band over which the scene's own power law is fitted. It must sit where no
# 8 mm format is yet rolling off, so that the fit describes the footage rather
# than the format.
FIT_BAND_MHZ = (0.8, 2.5)

# Bands the verdict is built from, all read against the clip's own noise shelf.
#
# The shelf is the flat high-frequency plateau a capture settles onto once no
# recorded detail remains: tape grain, capture noise and codec ringing. It must
# be read below the codec's own cutoff. An earlier version of this tool took
# the noise floor from 5.9-6.4 MHz, which on DV lies *past* that cutoff and so
# measured codec-suppressed near-silence rather than the noise actually present
# at 3-5 MHz. Every clip then appeared to carry signal far beyond its real
# bandwidth, and a VHS capture -- a ~3 MHz format -- was classified as Hi8.
SHELF_BAND_MHZ = (4.6, 5.4)

# Where a ~3 MHz format still has signal. Used to tell "this scene had no fine
# detail" apart from "this format could not record fine detail".
DETAIL_BAND_MHZ = (2.0, 3.0)

# Where the two classes differ: a ~5 MHz format still carries detail here, a
# ~3 MHz one has only noise.
DIAGNOSTIC_BAND_MHZ = (3.5, 4.5)

# How far the detail band must stand above the shelf before any verdict is
# offered. A blurred but full-bandwidth clip measured 5.5 dB here against
# 11.8-18.9 dB for clips carrying real detail.
DETAIL_MIN_DB = 9.0

# Decision thresholds on the diagnostic band's height above the shelf.
# Measured: 0.8 dB (blurred), 1.6 dB (VHS), 2.3 dB (known 3 MHz limited)
# against 5.9 dB (Digital8), 6.8 dB (unlimited), 7.0 dB (the Hi8 tape).
# The gap between the thresholds is left ambiguous rather than split.
# Calibrated against 98 clips from 84 tapes, sampled by golden-ratio
# refinement: 12 files from 10 known VHS tapes (ground truth for the low band),
# 33 files from 21 Hi8 tapes, and 53 Digital8 clips as a known high-bandwidth
# digital control.
#
#   known VHS tapes : 2.13 - 6.12 (seven of ten fall in 2.13-3.19)
#   Hi8 tape medians: 5.84 - 7.81
#   Digital8 clips  : 3.70 - 9.30
#
# The high threshold is 6.2 because the highest known VHS tape reaches 6.12.
# Below that a genuine VHS recording is called high-band, which for a
# provenance tool is the costlier error; above it, five of the 21 Hi8 tapes
# read ambiguous instead of high-band.
#
# The measurement is strongly content-dependent, and both tails prove it: the
# three highest VHS tapes were all high-motion material, while eight of 53
# Digital8 clips -- digitally recorded, the widest bandwidth here -- fall below
# the lowest Hi8 tape. So the classes separate as populations
# (medians 3.12, 6.79 and 6.83) but overlap clip by clip in both directions.
# A whole collection's distribution is strong evidence; one tape's number is
# weak, and one clip's is weaker still.
DISCRIMINANT_HIGH_BAND_MIN_DB = 6.2
DISCRIMINANT_LOW_BAND_MAX_DB = 4.0

# Rejected: comparing a clip against a band-limited copy of its own footage.
# It reads as an obvious control and was tried first, so it is recorded here to
# save the next person the experiment. It does not work with a shelf-relative
# discriminant: band-limiting leaves resampling ringing whose spectrum decays
# just as a real signal's does, so the copy scores nearly as high as the
# original (6.5 dB against 6.9 dB on a full-bandwidth clip) and corroborates
# nothing. A control would have to flatten the spectrum above the cutoff, not
# merely attenuate it.

# The shelf band is assumed to hold noise rather than picture detail. That
# holds for a DV capture, whose codec stops around 5.5-5.75 MHz, but not
# necessarily for a source that carries real detail further. A shelf still
# falling steeply across its own band is a sign the assumption has failed and
# the discriminant is understating the clip, so it is reported rather than
# silently trusted.
#
# Provisional, like the decision thresholds. Measured: 2.2 dB (VHS), 2.8 dB
# (Hi8), 3.4 dB (Digital8) for captures whose shelf really is noise, against
# 5.2 dB for a synthetic source deliberately rolling off inside the shelf band.
# An earlier value of 8.0 dB could not fire on any available material, which is
# worse than no check at all: it implies a guard that never runs.
SHELF_TILT_WARN_DB = 4.5

# Sampling is by temporal density, not by a fixed count. A fixed count spreads
# the same number of points over any duration, so a two-hour tape is sampled
# far more sparsely than a short clip and its detailed passages are missed --
# a nine-month Hi8 tape measured 4.96 dB at 16 points and 6.80 dB at 48, the
# difference between an ambiguous verdict and a clear one. Constant count is
# not constant coverage, and coverage is what the measurement depends on.
# Sampling refines progressively, and its positions come from a golden-ratio
# low-discrepancy sequence rather than an even grid.
#
# Two defects forced this. A fixed count is one draw and carries its luck:
# re-measuring a Hi8 tape at counts from 44 to 60 gave 5.03 to 6.82 dB, because
# changing the count moves every position. And an even grid aliases against
# periodic content -- an instructional tape that demonstrates, repeats, then
# shows slow motion has strong structure, and sampling it every 102s versus
# every 99s gave 6.02 dB versus 4.87 dB. Midpoint refinement does not escape
# that: its spacings stay commensurate with the grid it started from.
#
# The golden-ratio sequence fixes both. Positions for N points are a prefix of
# those for 2N, so refining adds material without disturbing what is already
# sampled, and the spacing is never periodic, so no content rhythm can be
# locked onto. Refining stops when a level moves the result by less than the
# tolerance, and that last change is reported as the convergence residual.
GOLDEN_RATIO_CONJUGATE = 0.6180339887498949
REFINE_START_POINTS = 16
# Must be a power of two: the loop doubles, so any other value is passed rather
# than enforced. Of 98 calibration clips, 44 settled at 32 points and 89 by
# 128, but two needed the full 512 and converged there. The cap bounds a
# pathological clip, not an ordinary one.
REFINE_MAX_POINTS = 512
REFINE_TOLERANCE_DB = 0.15

# Width of the box filter applied to the dB curve before bands are read, in
# bins, so that a single noisy bin cannot move a threshold.
SMOOTH_BINS = 9

# The percentile and sharpest-frame fraction are aggressive by design: they
# build an upper envelope, since what a tape *could* record is the question,
# not what an average frame happens to contain. They are not free parameters
# any more -- the thresholds above were calibrated with these exact values, so
# any future control must be measured with them unchanged or the thresholds
# do not apply to it.


def info(message):
    print(f"[INFO] {message}", file=sys.stderr)


def warn(message):
    print(f"[WARNING] {message}", file=sys.stderr)


class ClipError(Exception):
    """A failure confined to one clip.

    Raised instead of exiting so that a batch over many captures reports the
    files it could not read and still returns every result it did obtain. A
    single unreadable file in a long run must not discard the rest.
    """


def die(message, status=1):
    print(f"[ERROR] {message}", file=sys.stderr)
    raise SystemExit(status)


def usage_error(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    print("Try 'luma_bandwidth.py --help' for more information.", file=sys.stderr)
    raise SystemExit(2)


def parse_time(text):
    """Accept seconds, MM:SS, or HH:MM:SS.mmm on the container timeline."""
    parts = str(text).split(":")
    if len(parts) > 3:
        raise argparse.ArgumentTypeError(f"not a time: {text!r}")
    try:
        seconds = 0.0
        for part in parts:
            seconds = seconds * 60.0 + float(part)
    except ValueError:
        raise argparse.ArgumentTypeError(f"not a time: {text!r}")
    if seconds < 0:
        raise argparse.ArgumentTypeError(f"must not be negative: {text!r}")
    return seconds


def positive_int(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"must be 1 or greater, got {value}")
    return value


def fraction(text):
    value = float(text)
    if not 0.0 < value <= 1.0:
        raise argparse.ArgumentTypeError(f"must be within (0, 1], got {value}")
    return value


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="luma_bandwidth.py",
        usage="%(prog)s [options] FILE [FILE ...]",
        description="Estimate recorded luma bandwidth to distinguish a Hi8 "
                    "recording from a Video8 one.",
        epilog="""\
Examples
--------
Classify one capture:

    luma_bandwidth.py capture.dv

Compare several captures against each other on one scale:

    luma_bandwidth.py day1.dv day2.dv day3.dv

Machine-readable output for a batch, sampling only the first ten minutes:

    luma_bandwidth.py --json --duration 10:00 -- *.dv

Dependencies
------------
ffmpeg, ffprobe, numpy

What the reported numbers mean, how the thresholds were calibrated, and where
the measurement fails are documented in the README beside this script.
""",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("files", nargs="+", metavar="FILE",
                   help="capture(s) to analyze; prefix with LABEL= to name one")
    p.add_argument("--start", type=parse_time, default=5.0, metavar="TIME",
                   help="skip this much at the head (default: 5)")
    p.add_argument("--duration", type=parse_time, default=None, metavar="TIME",
                   help="analyze only this much from --start (default: all)")
    p.add_argument("--segments", type=positive_int, default=None, metavar="N",
                   help="fixed number of sampling points, disabling "
                        "refinement (default: refine until the result settles)")
    p.add_argument("--frames", type=positive_int, default=16, metavar="N",
                   help="frames read at each sampling point (default: 16)")
    p.add_argument("--sharp-fraction", type=fraction, default=0.25, metavar="F",
                   help="fraction of sharpest frames kept (default: 0.25)")
    p.add_argument("--percentile", type=float, default=99.5, metavar="P",
                   help="percentile of line power kept per bin (default: 99.5)")
    p.add_argument("--sample-rate", type=float, default=None, metavar="MHZ",
                   help="luma sample rate; only needed if the capture was "
                        "rescaled (default: 13.5, per BT.601)")
    p.add_argument("--json", action="store_true",
                   help="emit results as JSON instead of a table")
    p.add_argument("--output", metavar="FILE",
                   help="write JSON results to FILE instead of stdout")
    p.add_argument("--force", action="store_true",
                   help="overwrite an existing --output file")
    p.add_argument("--quiet", action="store_true",
                   help="suppress progress reporting on stderr")
    p.add_argument("--verbose", action="store_true",
                   help="add the per-band spectrum and the diagnostics behind "
                        "the verdict")
    p.add_argument("-V", "--version", action="version",
                   version=f"luma_bandwidth.py {__version__}")
    args = p.parse_args(argv)
    if args.percentile <= 0 or args.percentile > 100:
        usage_error(f"--percentile must be within (0, 100], got {args.percentile}")
    if args.sample_rate is not None and args.sample_rate <= 0:
        usage_error(f"--sample-rate must be positive, got {args.sample_rate}")
    if args.force and not args.output:
        usage_error("--force applies only with --output")
    return args


def probe(path):
    """Return (width, height, duration) for the first video stream."""
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=width,height",
         "-show_entries", "format=duration", "-of", "json", "--", path],
        capture_output=True, text=True)
    if result.returncode != 0:
        detail = result.stderr.strip().splitlines()
        raise ClipError("could not probe it"
                        + (f": {detail[-1]}" if detail else ""))
    try:
        parsed = json.loads(result.stdout)
        stream = parsed["streams"][0]
        width, height = int(stream["width"]), int(stream["height"])
        duration = float(parsed["format"]["duration"])
    except (KeyError, IndexError, ValueError, json.JSONDecodeError):
        raise ClipError("no usable video stream")
    if width <= 2 * EDGE_COLUMNS:
        raise ClipError(f"only {width} pixels wide; too narrow to analyze")
    return width, height, duration


def read_frames(path, start, count, width, height):
    """Decode `count` luma frames starting at `start` seconds."""
    chain = "format=gray"
    result = subprocess.run(
        ["ffmpeg", "-v", "error", "-ss", f"{start:.3f}", "-i", path,
         "-frames:v", str(count), "-vf", chain, "-f", "rawvideo", "-"],
        capture_output=True)
    frame_bytes = width * height
    decoded = len(result.stdout) // frame_bytes
    if decoded == 0:
        return np.empty((0, height, width), np.uint8)
    return np.frombuffer(result.stdout[:decoded * frame_bytes],
                         np.uint8).reshape(decoded, height, width)


def line_power(frames, width):
    """Power spectrum of every active picture line, shaped (frames, lines, bins).

    Each line is analyzed on its own. Lines are independent samples of the same
    horizontal channel, which is what is being characterized; a 2-D transform
    would mix in vertical structure, and vertical resolution is set by the line
    standard rather than by the recording mode.
    """
    active = frames[:, :, EDGE_COLUMNS:width - EDGE_COLUMNS].astype(np.float64)
    n_frames, n_lines, n_pixels = active.shape
    flat = active.reshape(-1, n_pixels)
    flat = flat - flat.mean(axis=1, keepdims=True)
    spectrum = np.fft.rfft(flat * np.hanning(n_pixels), axis=1)
    power = spectrum.real ** 2 + spectrum.imag ** 2
    return power.reshape(n_frames, n_lines, -1)


def sample_positions(span_start, span_end, count, first=0):
    """Sampling times `first` through `count`, low-discrepancy and nested."""
    span = span_end - span_start
    return [span_start + ((i * GOLDEN_RATIO_CONJUGATE) % 1.0) * span
            for i in range(first, count)]


def sample_at(path, times, width, height, args, quiet, name, level):
    """Decode the frames at each of `times`, returning their line spectra."""
    blocks = []
    for index, when in enumerate(times):
        frames = read_frames(path, float(when), args.frames, width, height)
        if frames.size:
            blocks.append(line_power(frames, width))
        if not quiet and args.verbose:
            info(f"    level {level}, point {index + 1}/{len(times)} "
                 f"at {when:.1f}s, {len(frames)} frames")
    return blocks


def envelope_from(blocks, args, sample_rate_hz, meta):
    """Reduce accumulated line spectra to one percentile envelope."""
    power = np.concatenate(blocks, axis=0)
    n_bins = power.shape[-1]
    n_pixels = 2 * (n_bins - 1)
    freq_mhz = np.arange(n_bins) * sample_rate_hz / n_pixels / 1e6

    # Keep the sharpest frames only. A soft or flat frame cannot demonstrate
    # bandwidth, and averaging it in biases every estimate downward.
    ref = power[:, :, band_mask(freq_mhz, REF_BAND_MHZ)].mean(axis=(1, 2))
    detail = power[:, :, band_mask(freq_mhz, (2.0, 4.0))].mean(axis=(1, 2))
    sharpness = detail / np.maximum(ref, 1e-12)
    keep_count = max(1, int(round(len(sharpness) * args.sharp_fraction)))
    select = np.argsort(sharpness)[-keep_count:]
    if select.size == 0:
        raise ClipError("no frames survived sharpness selection")
    power = power[select]

    psd = np.percentile(power.reshape(-1, n_bins), args.percentile, axis=0)
    env = dict(meta)
    env.update({"freq_mhz": freq_mhz, "psd": psd,
                "frames_kept": int(power.shape[0]),
                "lines": int(power.shape[0] * power.shape[1])})
    return env


def measure(path, args, sample_rate_hz, quiet=False):
    """Sample the clip until the discriminant stops moving, and return it."""
    width, height, duration = probe(path)
    if width != 720 and args.sample_rate is None:
        warn(f"{os.path.basename(path)} is {width} pixels wide, not 720; the "
             "assumed 13.5 MHz sample rate may be wrong -- see --sample-rate")

    span_start = min(args.start, max(0.0, duration - 1.0))
    span_end = duration if args.duration is None else min(
        duration, span_start + args.duration)
    # Leave the tail alone: run-outs are often blank, noise, or unrecorded.
    span_end = max(span_start + 1.0, span_end - 5.0)
    name = os.path.basename(path)
    meta = {"path": path, "width": width, "height": height,
            "duration": duration}

    if args.segments is not None:
        # An explicit count means one fixed pass, no refinement.
        times = sample_positions(span_start, span_end, args.segments)
        blocks = sample_at(path, times, width, height, args, quiet, name, 0)
        if not blocks:
            raise ClipError("no frames could be decoded")
        env = envelope_from(blocks, args, sample_rate_hz, meta)
        env.update({"segments": len(times), "refine_history": [],
                    "residual_db": float("nan"), "converged": None})
        if not quiet:
            info(f"  {len(times)} points (fixed) -> "
                 f"{analyze(env)['discriminant_db']:.2f} dB")
        return env

    count = REFINE_START_POINTS
    times = sample_positions(span_start, span_end, count)
    blocks = sample_at(path, times, width, height, args, quiet, name, 0)
    if not blocks:
        raise ClipError("no frames could be decoded")
    env = envelope_from(blocks, args, sample_rate_hz, meta)
    history = [analyze(env)["discriminant_db"]]
    converged = False
    level = 0
    if not quiet:
        info(f"  level 0: {count} points -> {history[-1]:.2f} dB")

    while count < REFINE_MAX_POINTS:
        level += 1
        # The next block of the same sequence: every earlier point is retained,
        # so this refines the estimate rather than redrawing it.
        added = sample_positions(span_start, span_end, count * 2, first=count)
        blocks += sample_at(path, added, width, height, args, quiet,
                            name, level)
        count *= 2
        times = times + added
        env = envelope_from(blocks, args, sample_rate_hz, meta)
        history.append(analyze(env)["discriminant_db"])
        moved = abs(history[-1] - history[-2])
        if moved <= REFINE_TOLERANCE_DB:
            converged = True
        if not quiet:
            note = f" (converged, residual {moved:.2f} dB)" if converged else ""
            info(f"  level {level}: {count} points -> "
                 f"{history[-1]:.2f} dB{note}")
        if converged:
            break

    residual = abs(history[-1] - history[-2]) if len(history) > 1 else float("nan")
    if not converged and not quiet:
        warn(f"{name}: still moving by {residual:.2f} dB at "
             f"{len(times)} sampling points; the value is unsettled")
    env.update({"segments": len(times), "refine_history": history,
                "residual_db": residual, "converged": converged})
    return env


def band_mask(freq_mhz, band):
    return (freq_mhz >= band[0]) & (freq_mhz <= band[1])


def smooth(values, width=SMOOTH_BINS):
    return np.convolve(values, np.ones(width) / width, mode="same")


def analyze(env):
    """Derive rolloff metrics from an envelope.

    Everything is referenced to the clip's own high-frequency noise shelf
    rather than to an absolute floor, which makes the reading independent of
    how noisy the tape was and of where the capture codec stops.
    """
    freq, psd = env["freq_mhz"], env["psd"]
    reference = psd[band_mask(freq, REF_BAND_MHZ)].mean()
    with np.errstate(divide="ignore"):
        level_db = 10 * np.log10(np.maximum(psd, 1e-30) / reference)
    curve = smooth(level_db)

    shelf_db = float(curve[band_mask(freq, SHELF_BAND_MHZ)].min())
    detail_db = float(curve[band_mask(freq, DETAIL_BAND_MHZ)].mean()) - shelf_db
    discriminant_db = (float(curve[band_mask(freq, DIAGNOSTIC_BAND_MHZ)].mean())
                       - shelf_db)

    shelf_band = band_mask(freq, SHELF_BAND_MHZ)
    shelf_levels = curve[shelf_band]
    shelf_tilt_db = float(shelf_levels[0] - shelf_levels[-1])

    # Fit the scene's own falloff where no 8 mm format is limiting yet, and
    # extrapolate it as the "nothing is rolling off" baseline.
    fit = band_mask(freq, FIT_BAND_MHZ)
    if fit.sum() < 3:
        raise ClipError("the analyzed band is too narrow to fit a scene "
                        "power law")
    slope, intercept = np.polyfit(np.log10(freq[fit]), level_db[fit], 1)
    with np.errstate(divide="ignore"):
        model_db = slope * np.log10(np.maximum(freq, 1e-9)) + intercept
    excess_db = level_db - model_db

    # The knee search starts immediately above the fit band, so the smallest
    # value it can return is the first bin past FIT_BAND_MHZ[1]. A result there
    # is censored -- rolloff was already under way before the algorithm could
    # look -- and must not be read as a measured cutoff.
    searchable = np.where(freq > FIT_BAND_MHZ[1])[0]
    knee_floor = float(freq[searchable[0]]) if searchable.size else float("nan")

    def knee(drop_db):
        """Lowest frequency past the fit band that has fallen `drop_db` below
        the extrapolated power law and stays down. Requiring it to stay down
        rejects a single noisy bin."""
        for i in np.where(freq > FIT_BAND_MHZ[1])[0]:
            tail = excess_db[i:][freq[i:] <= 6.0]
            if excess_db[i] <= -drop_db and np.all(tail <= -drop_db + 2.0):
                return float(freq[i])
        return float("nan")

    def edge(above_shelf_db):
        """Highest frequency, below the shelf band's top, at which the curve
        still stands this far above the shelf.

        Only the 6 dB edge is reported. A 3 dB edge was tried and dropped: it
        sits close enough to the shelf that noise alone carries it far past the
        real bandwidth, reading 4.94 MHz on a VHS capture limited to ~3 MHz.
        """
        searchable = freq <= SHELF_BAND_MHZ[1]
        found = np.where((curve >= shelf_db + above_shelf_db)
                         & (freq > 1.0) & searchable)[0]
        return float(freq[found[-1]]) if found.size else float("nan")

    return {
        "freq_mhz": freq, "level_db": level_db, "curve_db": curve,
        "excess_db": excess_db, "slope_db_per_decade": float(slope),
        "knee_floor_mhz": knee_floor,
        "shelf_db": shelf_db, "detail_db": detail_db,
        "discriminant_db": discriminant_db, "shelf_tilt_db": shelf_tilt_db,
        "edge_6db_mhz": edge(6.0),
        "knee_3db_mhz": knee(3.0), "knee_6db_mhz": knee(6.0),
        "knee_12db_mhz": knee(12.0),
    }


def classify(actual):
    """Return (verdict, basis, detail) for one clip.

    The verdict rests on how far the 3.5-4.5 MHz band stands above the clip's
    own noise shelf. A ~3 MHz format has only noise in both, so the difference
    collapses; a ~5 MHz format still carries detail in the diagnostic band and
    the difference opens up.

    Verdicts name the band, not the format. The measurement cannot separate
    Video8 from any other ~3 MHz format -- VHS and Betamax read alike -- so
    calling a low-band result "Video8" would overclaim, and would be simply
    wrong for a Betamax capture. It says what the recording channel could
    carry; which format supplied that channel is the caller's inference.
    """
    detail = actual["detail_db"]
    value = actual["discriminant_db"]
    measured = (f"{value:.1f} dB in {DIAGNOSTIC_BAND_MHZ[0]}-"
                f"{DIAGNOSTIC_BAND_MHZ[1]} MHz above the clip's own noise shelf")

    if detail < DETAIL_MIN_DB:
        return ("indeterminate", "insufficient detail",
                f"only {detail:.1f} dB of signal above the shelf in "
                f"{DETAIL_BAND_MHZ[0]}-{DETAIL_BAND_MHZ[1]} MHz, where any 8 mm "
                "format still records: the scene never carried enough fine "
                "detail to demonstrate bandwidth, which is not evidence of a "
                "low-band format")

    if value >= DISCRIMINANT_HIGH_BAND_MIN_DB:
        absolute = "likely high-band (Hi8 class)"
    elif value <= DISCRIMINANT_LOW_BAND_MAX_DB:
        absolute = "likely low-band (Video8 / VHS class)"
    else:
        absolute = "ambiguous"

    return (absolute, "noise-shelf discriminant", measured)


def report(label, env, metrics, verdict, verbose=False):
    """One clip's result: a short summary, or everything behind it."""
    freq = env["freq_mhz"]
    print(f"\n=== {label}")
    settled = ("converged" if env.get("converged")
               else "NOT converged" if env.get("converged") is False else "fixed")
    residual = env.get("residual_db")
    detail = (f", residual {residual:.2f} dB"
              if residual is not None and np.isfinite(residual) else "")
    print(f"    {env['width']}x{env['height']}, {env['duration']:.0f}s, "
          f"{env['segments']} sampling points, {settled}{detail}")

    # A knee sitting on the fit-band floor is censored, not measured.
    knee3 = metrics["knee_3db_mhz"]
    floored = np.isfinite(knee3) and knee3 <= metrics["knee_floor_mhz"] + 1e-9
    knee_text = (f"<={FIT_BAND_MHZ[1]:.1f} MHz" if floored
                 else f"~{knee3:.1f} MHz")

    if verbose:
        at_shelf = metrics["curve_db"] <= metrics["shelf_db"] + 1.5
        if env.get("refine_history"):
            steps = " -> ".join(f"{x:.2f}" for x in env["refine_history"])
            print(f"    refinement: {steps} dB")
        print(f"    {env['frames_kept']} frames / {env['lines']} lines analyzed")
        print(f"    scene power law over {FIT_BAND_MHZ[0]}-{FIT_BAND_MHZ[1]} MHz: "
              f"{metrics['slope_db_per_decade']:.1f} dB/decade")
        print("\n      band (MHz)     level   vs power law")
        step = 0.25
        for low in np.arange(0.5, min(6.5, freq[-1]), step):
            band = (freq >= low) & (freq < low + step)
            if not band.any():
                continue
            if at_shelf[band].mean() > 0.5:
                print(f"    {low:4.2f}-{low + step:4.2f}      -- at noise shelf --")
                continue
            level = metrics["level_db"][band].mean()
            excess = metrics["excess_db"][band].mean()
            bar = "#" * max(0, int(round((level + 45) / 1.2)))
            print(f"    {low:4.2f}-{low + step:4.2f}  {level:8.2f} dB "
                  f"{excess:+8.2f} dB  {bar}")
        print(f"\n    noise shelf ({SHELF_BAND_MHZ[0]}-{SHELF_BAND_MHZ[1]} MHz): "
              f"{metrics['shelf_db']:.1f} dB")
        floor_note = ("  (at the fit-band floor; rolloff began before it "
                      "could be measured)" if floored else "")
        print(f"    rolloff knee vs power law:      "
              f"-3 dB {metrics['knee_3db_mhz']:.2f}"
              f"  -6 dB {metrics['knee_6db_mhz']:.2f}"
              f"  -12 dB {metrics['knee_12db_mhz']:.2f} MHz{floor_note}")

    tilt = metrics["shelf_tilt_db"]
    flag = "  <-- shelf may not be noise" if tilt > SHELF_TILT_WARN_DB else ""
    print(f"    discriminant {metrics['discriminant_db']:5.2f} dB   "
          f"detail over shelf {metrics['detail_db']:5.1f} dB   "
          f"shelf tilt {tilt:.1f} dB{flag}")

    if verdict:
        if verdict[0] == "indeterminate":
            print(f"    bandwidth not established: only "
                  f"{metrics['detail_db']:.1f} dB of detail above the shelf")
        else:
            print(f"    strong energy through ~{metrics['edge_6db_mhz']:.1f} MHz, "
                  f"rolloff from {knee_text}")
        print(f"    {verdict[0]}")
        if verbose:
            print(f"      basis: {verdict[1]}")
            print(f"      {verdict[2]}")


def summary_table(results):
    """One line per clip, so a batch can be read at a glance."""
    print(f"\n=== summary ({len(results)} clips)")
    width = max(len(r["verdict"][0]) for r in results) + 2
    print(f"  {'discr':>7}{'detail':>8}{'pts':>6}  {'verdict':<{width}}clip")
    for entry in sorted(results, key=lambda r: r["metrics"]["discriminant_db"]):
        m, e = entry["metrics"], entry["env"]
        mark = "" if e.get("converged") is not False else " (unsettled)"
        print(f"  {m['discriminant_db']:7.2f}{m['detail_db']:8.1f}"
              f"{e['segments']:6d}  {entry['verdict'][0]:<{width}}"
              f"{entry['label'][-44:]}{mark}")


def comparison_table(results):
    print("\n=== comparison (dB relative to each clip's own "
          f"{REF_BAND_MHZ[0]}-{REF_BAND_MHZ[1]} MHz band)")
    labels = [r["label"] for r in results]
    print("   MHz  " + "".join(f"{l[:15]:>17}" for l in labels))
    freq = results[0]["env"]["freq_mhz"]
    for low in np.arange(1.0, min(6.5, freq[-1]), 0.5):
        band = (freq >= low) & (freq < low + 0.5)
        if not band.any():
            continue
        cells = ""
        for r in results:
            shelf = (r["metrics"]["curve_db"]
                     <= r["metrics"]["shelf_db"] + 1.5)
            if shelf[band].mean() > 0.5:
                cells += f"{'at shelf':>17}"
            else:
                cells += f"{r['metrics']['level_db'][band].mean():17.2f}"
        print(f"  {low:4.1f}{cells}")


def json_payload(results):
    out = []
    for r in results:
        entry = {
            "label": r["label"], "path": r["env"]["path"],
            "width": r["env"]["width"], "height": r["env"]["height"],
            "duration_s": round(r["env"]["duration"], 3),
            "segments": r["env"]["segments"],
            "refine_history": [round(x, 3) for x in r["env"].get("refine_history", [])],
            "residual_db": (None if not np.isfinite(r["env"].get("residual_db", float("nan")))
                            else round(r["env"]["residual_db"], 3)),
            "converged": r["env"].get("converged"),
            "frames_analyzed": r["env"]["frames_kept"],
            "lines_analyzed": r["env"]["lines"],
            "noise_shelf_db": round(r["metrics"]["shelf_db"], 2),
            "detail_over_shelf_db": round(r["metrics"]["detail_db"], 2),
            "discriminant_db": round(r["metrics"]["discriminant_db"], 2),
            "scene_slope_db_per_decade": round(r["metrics"]["slope_db_per_decade"], 2),
        }
        entry["shelf_tilt_db"] = round(r["metrics"]["shelf_tilt_db"], 2)
        entry["knee_3db_at_fit_floor"] = bool(
            np.isfinite(r["metrics"]["knee_3db_mhz"])
            and r["metrics"]["knee_3db_mhz"] <= r["metrics"]["knee_floor_mhz"] + 1e-9)
        for key in ("edge_6db_mhz",
                    "knee_3db_mhz", "knee_6db_mhz", "knee_12db_mhz"):
            value = r["metrics"][key]
            entry[key] = None if not np.isfinite(value) else round(value, 3)
        if r["verdict"]:
            entry["classification"] = r["verdict"][0]
            entry["basis"] = r["verdict"][1]
            entry["detail"] = r["verdict"][2]
        out.append(entry)
    return out


def main(argv=None):
    args = parse_args(argv)
    required_tools = ("ffmpeg", "ffprobe")
    missing = [name for name in required_tools if shutil.which(name) is None]
    if missing:
        die(f"{', '.join(missing)} required but not found on PATH")
    if args.output and os.path.exists(args.output) and not args.force:
        die(f"{args.output} exists; pass --force to overwrite")

    sample_rate_hz = (args.sample_rate * 1e6 if args.sample_rate
                      else BT601_LUMA_RATE_HZ)
    quiet = args.quiet
    results = []
    failures = []
    total = len(args.files)
    for index, spec in enumerate(args.files, start=1):
        label, sep, path = spec.partition("=")
        if not sep:
            label, path = os.path.basename(spec), spec
        try:
            if not os.path.exists(path):
                raise ClipError("no such file")
            if not quiet:
                info(f"analyzing {label} ({index}/{total})")
            env = measure(path, args, sample_rate_hz, quiet)
            metrics = analyze(env)
            if metrics["shelf_tilt_db"] > SHELF_TILT_WARN_DB:
                warn(f"{label}: the noise shelf falls "
                     f"{metrics['shelf_tilt_db']:.1f} dB across "
                     f"{SHELF_BAND_MHZ[0]}-{SHELF_BAND_MHZ[1]} MHz, so it may "
                     "still carry picture detail; the discriminant understates "
                     "this clip and a high-band verdict is conservative")
            verdict = classify(metrics)
        except ClipError as error:
            warn(f"{label}: {error}")
            failures.append({"label": label, "path": path, "error": str(error)})
            continue
        results.append({"label": label, "env": env, "metrics": metrics,
                        "verdict": verdict})
        if not quiet and total > 1:
            info(f"  {label}: {metrics['discriminant_db']:.1f} dB -> "
                 f"{verdict[0]}")

    if not results:
        die("no clip could be analyzed")

    if args.json or args.output:
        payload = json_payload(results)
        if failures:
            payload.append({"failures": failures})
        text = json.dumps(payload, indent=2)
        if args.output:
            with open(args.output, "w") as handle:
                handle.write(text + "\n")
            os.chmod(args.output, 0o644)
            if not quiet:
                info(f"wrote {args.output}")
        else:
            print(text)
    else:
        for entry in results:
            report(entry["label"], entry["env"], entry["metrics"],
                   entry["verdict"], args.verbose)
        if len(results) > 1:
            summary_table(results)
            if args.verbose:
                comparison_table(results)
    if failures:
        warn(f"{len(failures)} of {total} clips could not be analyzed:")
        for failure in failures:
            warn(f"  {failure['label']}: {failure['error']}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
