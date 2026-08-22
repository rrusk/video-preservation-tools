#!/usr/bin/env python3
"""Report how far each chapter mark sits from the scene cut it should name.

A chapter mark is normally placed at the first frame of a new scene. This tool
measures that: for every mark it finds the nearest detected cut and reports the
distance in frames. Marks that land within a frame are confirmed; the rest are
listed for review.

What this tool can and cannot judge
-----------------------------------
It measures proximity to visual discontinuities. It cannot judge why a mark is
where it is. A chapter may deliberately label a new activity, participant,
song, location or subsection within one continuous take, and such a mark is
correct while coinciding with no cut at all. A mark that does not sit on a cut
is therefore a *non-cut placement*, not a defect: it is worth reviewing only
where cut alignment was actually intended.

What the tool is good for is the systematic case -- a whole set displaced, or
drifting -- because that has a cause outside anyone's editorial intent.

What a "no cut" result means
----------------------------
It means undetectable, not wrong. Continuous footage -- a single take of a
song, a game, a long walk -- has no scene change between its
chapters, so nothing can be measured there. A tape of continuous action will
report many such marks and still be perfectly chaptered. Use --explain to see
what is actually near a mark before concluding anything about it.

Systematic errors have a shape
------------------------------
One bad mark is a slip. Every mark late by the same amount is a shift, usually
because the media was trimmed after the chapters were written. A residual that
grows down the tape is an accumulation -- frames missing from the media
relative to whatever the marks were made against. The summary reports which
pattern, if any, the measurements fit, because the three call for different
repairs. retime_chapters.py applies them.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "libexec"))
import cut_scan  # noqa: E402

__version__ = "1.0.0"

DEFAULT_TOLERANCE = 1.2      # frames; a mark this close counts as on the cut

# Checked before any work, so a host without ffmpeg gets one clear line.
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")


def read_marks(path):
    """[(seconds, title)] from a chapters_raw.tsv."""
    marks = []
    with open(path, encoding="utf-8") as handle:
        header = next(handle, "")
        if not header.startswith("dv_secs"):
            sys.exit(f"[ERROR] not a chapters_raw.tsv (no dv_secs header): {path}")
        for line in handle:
            if not line.strip():
                continue
            secs, _, title = line.rstrip("\n").split("\t")
            marks.append((float(secs), title))
    if not marks:
        sys.exit(f"[ERROR] no chapters in {path}")
    return marks


def read_embedded(media):
    """[(seconds, title)] from the media's own chapter track."""
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-show_chapters", "-of", "json", media],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
    chapters = json.loads(out or "{}").get("chapters", [])
    if not chapters:
        sys.exit(f"[ERROR] {media} has no embedded chapters")
    return [(float(c["start_time"]), c.get("tags", {}).get("title", ""))
            for c in chapters]


def annotations_for(media):
    stem, _ = os.path.splitext(media)
    return os.path.join(stem + ".annotations", "chapters_raw.tsv")


def measure(media, marks, fps, args):
    """One record per mark: its nearest cut, the distance, and every candidate.

    The candidate list is what makes a whole-set diagnosis possible. Per-mark
    "nearest cut" is a good answer when a mark is nearly right and a actively
    misleading one when the whole set is displaced: the truly corresponding cut
    is then far away, and some unrelated cut is nearer. Keeping every candidate
    lets diagnose() find the offset that explains the most marks at once.
    """
    results = []
    for number, (mark, title) in enumerate(marks, 1):
        if args.only and number != args.only:
            continue
        # A mark at zero has no earlier frame to differ from, so the detector's
        # hit on the first frame is an artefact. Never counted as agreement.
        if mark <= 1.5 / fps:   # frame 0 or 1: nothing precedes it
            results.append(dict(n=number, mark=mark, title=title,
                                cut=None, delta=None, status="at-start", candidates=[]))
            continue

        near = cut_scan.cuts_near(media, mark, span=args.span,
                                  threshold=args.threshold, lead=args.lead, fps=fps)
        best = min(near, key=lambda c: abs(c - mark)) if near else None
        if best is not None and abs(best - mark) * fps <= args.tolerance:
            results.append(dict(n=number, mark=mark, title=title, cut=best,
                                delta=(best - mark) * fps, status="on-cut",
                                candidates=[(best - mark) * fps]))
            continue

        # Not on a cut: widen, and keep everything found, so a displaced set
        # can still be recognised as displaced rather than as noise.
        wide = cut_scan.cuts_near(media, mark, span=args.wide_span,
                                  threshold=args.threshold, lead=args.lead, fps=fps)
        candidates = [(c - mark) * fps for c in wide]
        if not wide:
            results.append(dict(n=number, mark=mark, title=title,
                                cut=None, delta=None, status="no-cut", candidates=[]))
            continue
        best = min(wide, key=lambda c: abs(c - mark))
        delta = (best - mark) * fps
        status = "off-cut" if abs(delta) <= args.span * fps else "distant"
        results.append(dict(n=number, mark=mark, title=title, cut=best,
                            delta=delta, status=status, candidates=candidates))
    return results


# Candidate offsets belonging to one systematic error are not identical: a set
# that is displaced AND drifting produces a run of offsets a frame or two
# apart. They are grouped by gap rather than by distance from a seed value, so
# such a run forms one cluster instead of fragmenting into singletons.
CLUSTER_GAP = 4.0        # frames


def offset_cluster(results):
    """{chapter number: delta} for the largest group of consistent candidates.

    Exactly one delta per mark: whichever of its candidates sits closest to the
    cluster's centre. A mark near several cuts must not be able to outvote the
    rest, nor to widen the cluster on its own.
    """
    points = sorted((delta, r["n"]) for r in results for delta in r["candidates"])
    if not points:
        return {}
    clusters, current = [], [points[0]]
    for point in points[1:]:
        if point[0] - current[-1][0] <= CLUSTER_GAP:
            current.append(point)
        else:
            clusters.append(current)
            current = [point]
    clusters.append(current)

    best = max(clusters, key=lambda c: len({n for _, n in c}))
    centre = sorted(d for d, _ in best)[len(best) // 2]
    chosen = {}
    for delta, mark in best:
        if mark not in chosen or abs(delta - centre) < abs(chosen[mark] - centre):
            chosen[mark] = delta
    return chosen


def drift_evidence(pairs, tolerance):
    """Does displacement actually change with position in the tape?

    Cluster width is not drift. A set whose marks are almost all on their cut,
    with two or three outliers, produces a wide cluster and no trend whatever;
    calling that drift and recommending a whole-set --snap would move every
    correct mark to repair a handful of wrong ones. So a drift verdict has to
    survive five separate tests, and failing any one of them means the
    displacement is not explained by a trend.

    Returns (is_drift, description) where description names what was measured.
    """
    if len(pairs) < 6:
        return False, "too few measurable marks to fit a trend"
    times = [t for t, _ in pairs]
    deltas = [d for _, d in pairs]

    # 1. Enough marks actually displaced. A mostly-zero population cannot
    #    evidence a trend no matter how far its outliers reach.
    displaced = [d for d in deltas if abs(d) > tolerance]
    if len(displaced) < max(4, 0.4 * len(pairs)):
        return False, (f"only {len(displaced)} of {len(pairs)} measurable marks are "
                       f"displaced at all")

    # 2. A real slope, and 3. a meaningful predicted change end to end.
    mean_t = sum(times) / len(times)
    mean_d = sum(deltas) / len(deltas)
    denominator = sum((t - mean_t) ** 2 for t in times)
    if denominator <= 0:
        return False, "marks share a single position; no trend can be fitted"
    slope = sum((t - mean_t) * (d - mean_d) for t, d in pairs) / denominator
    intercept = mean_d - slope * mean_t
    predicted = slope * (times[-1] - times[0])
    if abs(predicted) <= 2 * tolerance:
        return False, (f"the fitted trend predicts only {predicted:+.1f} frames across "
                       f"the whole tape")

    # 4. Movement in one direction. Whole-frame steps from missing frames are
    #    allowed, so this is "predominantly monotonic", not strictly so.
    steps = [b - a for a, b in zip(deltas, deltas[1:])]
    if steps:
        forward = sum(1 for s in steps if s >= -tolerance / 2)
        backward = sum(1 for s in steps if s <= tolerance / 2)
        if max(forward, backward) / len(steps) < 0.8:
            return False, "displacement changes direction too often to be a trend"

    # 5. One trend genuinely explains the observations.
    residuals = [abs(d - (slope * t + intercept)) for t, d in pairs]
    if max(residuals) > 2 * tolerance:
        return False, (f"a single trend leaves residuals up to {max(residuals):.1f} "
                       f"frames")
    return True, (f"{deltas[0]:+.1f} frames at the first measurable mark to "
                  f"{deltas[-1]:+.1f} at the last, {len(displaced)} of {len(pairs)} "
                  f"displaced, residuals within {max(residuals):.1f}")


def diagnose(results, tolerance=DEFAULT_TOLERANCE):
    """Name the pattern in the measurements, when there is one."""
    measurable = [r for r in results if r["candidates"]]
    if len(measurable) < 4:
        return "too few measurable marks to judge a pattern"

    on_cut = [r for r in measurable if r["status"] == "on-cut"]
    if len(on_cut) == len(measurable):
        return "every measurable mark is on its cut"

    non_cut = sorted(r["n"] for r in measurable if r["status"] != "on-cut")
    isolated = (f"no systematic timing error: {len(on_cut)} of {len(measurable)} "
                f"measurable marks coincide with a detected cut; chapter(s) "
                f"{', '.join(map(str, non_cut))} do not. A mark need not sit on a "
                f"cut -- review only where cut alignment was intended")

    chosen = offset_cluster(results)
    if not chosen or len(chosen) / len(measurable) < 0.6:
        return (f"no systematic timing error found, and no single model fits: "
                f"{len(measurable) - len(on_cut)} of {len(measurable)} measurable "
                f"mark(s) do not coincide with a detected cut. Review only where "
                f"cut alignment was intended")

    by_time = {r["n"]: r["mark"] for r in measurable}
    pairs = sorted((by_time[n], d) for n, d in chosen.items() if n in by_time)
    deltas = [d for _, d in pairs]
    centre = sorted(deltas)[len(deltas) // 2]
    spread = max(deltas) - min(deltas)

    is_drift, why = drift_evidence(pairs, tolerance)

    # A set that is mostly correct is reported as mostly correct. Only strong
    # trend evidence overrides that, because the repair a drift verdict
    # recommends touches every mark.
    if len(on_cut) > 0.6 * len(measurable) and not is_drift:
        return isolated

    if is_drift:
        lead = "shift plus drift" if abs(centre) > tolerance else "accumulating drift"
        return (f"{lead}: {why}. No single shift fits; use retime_chapters.py --snap")

    if abs(centre) > tolerance and spread <= 2 * tolerance:
        return (f"uniform shift: {len(chosen)} of {len(measurable)} measurable marks "
                f"are displaced by about {centre:+.0f} frames "
                f"(retime_chapters.py --shift {-round(centre)})")

    if abs(centre) <= tolerance and spread <= 2 * tolerance:
        return isolated

    return (f"{isolated}. A whole-set trend was considered and rejected: {why}")


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(__file__),
        description="Report how far each chapter mark sits from its scene cut.",
        epilog="Marks are read from <stem>.annotations/chapters_raw.tsv unless "
               "--embedded is given. Distances are in frames; negative means "
               "the cut comes before the mark, i.e. the mark is late.")
    parser.add_argument("media", help="video the marks refer to (DV, MPG, MKV, MP4)")
    parser.add_argument("--chapters", metavar="FILE",
                        help="read marks from this chapters_raw.tsv instead")
    parser.add_argument("--embedded", action="store_true",
                        help="read the media's own chapter track instead of annotations")
    parser.add_argument("--tolerance", type=float, default=DEFAULT_TOLERANCE,
                        metavar="FRAMES",
                        help=f"a mark this close counts as on its cut (default: {DEFAULT_TOLERANCE})")
    parser.add_argument("--span", type=float, default=cut_scan.DEFAULT_SPAN,
                        metavar="SECONDS", help="search this far either side of a mark")
    parser.add_argument("--wide-span", type=float, default=8.0, metavar="SECONDS",
                        help="second, wider search for marks with no nearby cut, so "
                             "'misplaced' can be told from 'nothing to detect'")
    parser.add_argument("--threshold", type=float, default=cut_scan.DEFAULT_THRESHOLD,
                        metavar="SCORE", help="scene-change sensitivity, 0-1")
    parser.add_argument("--lead", type=float, default=cut_scan.DEFAULT_LEAD,
                        metavar="SECONDS", help="decoded and discarded before each search")
    parser.add_argument("--only", type=int, metavar="N", help="measure chapter N alone")
    parser.add_argument("--explain", type=int, metavar="N",
                        help="list every candidate cut near chapter N, at a lower "
                             "threshold, to resolve an ambiguous result")
    parser.add_argument("--json", action="store_true", help="emit the measurements as JSON")
    parser.add_argument("--strict", action="store_true",
                        help="exit 1 when any mark is off its cut")
    parser.add_argument("-V", "--version", action="version",
                        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args(argv)


def main(argv=None):
    try:
        return run(argv)
    except cut_scan.CutScanError as exc:
        sys.exit(f"[ERROR] {exc}")


def run(argv=None):
    args = parse_args(argv)
    missing = [command for command in REQUIRED_TOOLS if shutil.which(command) is None]
    if missing:
        sys.exit(f"[ERROR] not found: {', '.join(missing)} (sudo apt install ffmpeg)")
    if not os.path.isfile(args.media):
        sys.exit(f"[ERROR] media not found: {args.media}")

    if args.embedded:
        marks = read_embedded(args.media)
        source = "embedded chapter track"
    else:
        path = args.chapters or annotations_for(args.media)
        if not os.path.isfile(path):
            sys.exit(f"[ERROR] no chapters_raw.tsv at {path} (use --chapters or --embedded)")
        marks = read_marks(path)
        source = path

    num, den = cut_scan.frame_rate(args.media)
    fps = num / den

    if args.explain is not None:
        if not 1 <= args.explain <= len(marks):
            sys.exit(f"[ERROR] chapter {args.explain} is out of range (1-{len(marks)})")
        mark, title = marks[args.explain - 1]
        print(f"chapter {args.explain}: {title}")
        print(f"mark at {mark:.6f}s; candidates within {args.wide_span}s "
              f"at threshold {args.threshold / 2:g}\n")
        found = cut_scan.cuts_near(args.media, mark, span=args.wide_span,
                                   threshold=args.threshold / 2, lead=args.lead, fps=fps)
        if not found:
            print("  none -- nothing detectable here; this is normal in continuous footage")
        for cut in found:
            print(f"  {cut:12.3f}s  {cut - mark:+8.3f}s  {(cut - mark) * fps:+8.1f} frames")
        return 0

    results = measure(args.media, marks, fps, args)

    if args.json:
        print(json.dumps(dict(media=args.media, source=source, fps=fps,
                              results=results, diagnosis=diagnose(results, args.tolerance)), indent=2))
    else:
        print(f"{args.media}   ({len(marks)} marks from {source})")
        print(f"{'ch':>4} {'mark':>11} {'cut':>11} {'frames':>8}  {'status':<9} title")
        for r in results:
            cut = f"{r['cut']:11.3f}" if r["cut"] is not None else " " * 11
            delta = f"{r['delta']:8.1f}" if r["delta"] is not None else " " * 8
            print(f"{r['n']:>4} {r['mark']:11.3f} {cut} {delta}  {r['status']:<9} {r['title'][:44]}")
        counts = {}
        for r in results:
            counts[r["status"]] = counts.get(r["status"], 0) + 1
        print("\n" + ", ".join(f"{v} {k}" for k, v in sorted(counts.items())))
        print(f"diagnosis: {diagnose(results, args.tolerance)}")

    if args.strict and any(r["status"] in ("off-cut", "distant") for r in results):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
