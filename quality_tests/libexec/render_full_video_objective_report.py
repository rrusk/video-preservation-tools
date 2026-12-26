#!/usr/bin/env python3
"""Render retained libvmaf JSON measurements as a static HTML report."""

import argparse
import csv
import datetime as dt
import html
import json
import math
import shlex
import statistics
from fractions import Fraction
from itertools import combinations
from pathlib import Path

__version__ = "1.0.0"


def percentile(values, fraction):
    ordered = sorted(values)
    position = (len(ordered) - 1) * fraction
    low = math.floor(position)
    high = math.ceil(position)
    if low == high:
        return ordered[low]
    return ordered[low] * (high - position) + ordered[high] * (position - low)


def svg_plot(series):
    width, height = 1000, 300
    left, right, top, bottom = 55, 20, 20, 40
    plot_w, plot_h = width - left - right, height - top - bottom
    maximum = max(len(item["bins"]) for item in series)
    colors = ["#1769aa", "#c43d32", "#2e7d32", "#7b1fa2", "#ef6c00", "#00838f"]
    lines = []
    for score in (0, 20, 40, 60, 80, 100):
        y = top + plot_h * (100 - score) / 100
        lines.append(f'<line x1="{left}" y1="{y:.1f}" x2="{width-right}" y2="{y:.1f}" class="grid"/>')
        lines.append(f'<text x="{left-8}" y="{y+4:.1f}" text-anchor="end">{score}</text>')
    legend = []
    for index, item in enumerate(series):
        color = colors[index % len(colors)]
        points = []
        for position, value in enumerate(item["bins"]):
            x = left if maximum == 1 else left + plot_w * position / (maximum - 1)
            y = top + plot_h * (100 - max(0, min(100, value))) / 100
            points.append(f"{x:.1f},{y:.1f}")
        lines.append(f'<polyline points="{" ".join(points)}" fill="none" stroke="{color}" stroke-width="2"/>')
        legend.append(f'<span><i style="background:{color}"></i>{html.escape(item["label"])}</span>')
    return (
        f'<svg viewBox="0 0 {width} {height}" role="img" aria-label="VMAF across video">'
        + "".join(lines)
        + f'<text x="{width/2}" y="{height-7}" text-anchor="middle">Video progress (60 equal intervals)</text></svg>'
        + '<div class="legend">' + "".join(legend) + "</div>"
    )


def format_time(seconds):
    milliseconds = round(seconds * 1000)
    hours, remainder = divmod(milliseconds, 3_600_000)
    minutes, remainder = divmod(remainder, 60_000)
    secs, millis = divmod(remainder, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d}.{millis:03d}"


def rank_pair_windows(left, right, fps, count=10, duration=10, separation=30):
    left_scores = left["vmaf"]
    right_scores = right["vmaf"]
    if len(left_scores) != len(right_scores):
        raise ValueError(f"per-frame metric counts differ for {left['label']} and {right['label']}")
    frame_count = len(left_scores)
    window_frames = min(frame_count, max(1, round(fps * duration)))
    step_frames = max(1, round(fps))
    separation_frames = max(window_frames, round(fps * separation))
    signed = [a - b for a, b in zip(left_scores, right_scores)]
    absolute = [abs(value) for value in signed]
    prefix_signed = [0.0]
    prefix_absolute = [0.0]
    for signed_value, absolute_value in zip(signed, absolute):
        prefix_signed.append(prefix_signed[-1] + signed_value)
        prefix_absolute.append(prefix_absolute[-1] + absolute_value)
    candidates = []
    last_start = max(0, frame_count - window_frames)
    starts = list(range(0, last_start + 1, step_frames))
    if starts[-1] != last_start:
        starts.append(last_start)
    for start in starts:
        end = start + window_frames
        mean_absolute = (prefix_absolute[end] - prefix_absolute[start]) / window_frames
        mean_signed = (prefix_signed[end] - prefix_signed[start]) / window_frames
        candidates.append((mean_absolute, mean_signed, start, end))
    selected = []
    for mean_absolute, mean_signed, start, end in sorted(candidates, reverse=True):
        if any(abs(start - existing[2]) < separation_frames for existing in selected):
            continue
        peak_absolute = max(absolute[start:end])
        selected.append((mean_absolute, mean_signed, start, end, peak_absolute))
        if len(selected) == count:
            break
    return selected, absolute


def rank_activity_windows(values, fps, count=10, duration=10, separation=30):
    frame_count = len(values)
    window_frames = min(frame_count, max(1, round(fps * duration)))
    step_frames = max(1, round(fps))
    separation_frames = max(window_frames, round(fps * separation))
    prefix = [0.0]
    for value in values:
        prefix.append(prefix[-1] + value)
    last_start = max(0, frame_count - window_frames)
    starts = list(range(0, last_start + 1, step_frames))
    if starts[-1] != last_start:
        starts.append(last_start)
    candidates = []
    for start in starts:
        end = start + window_frames
        candidates.append(((prefix[end] - prefix[start]) / window_frames, start, end))
    selected = []
    for mean_score, start, end in sorted(candidates, reverse=True):
        if any(abs(start - existing[1]) < separation_frames for existing in selected):
            continue
        selected.append((mean_score, start, end, max(values[start:end])))
        if len(selected) == count:
            break
    return selected


def rank_detail_windows(si_values, luma_values, fps, count=10, duration=10, separation=30, min_luma=55):
    if len(si_values) != len(luma_values):
        raise ValueError("spatial-information and luma frame counts differ")
    frame_count = len(si_values)
    window_frames = min(frame_count, max(1, round(fps * duration)))
    step_frames = max(1, round(fps))
    separation_frames = max(window_frames, round(fps * separation))
    prefix_si = [0.0]
    prefix_luma = [0.0]
    for si, luma in zip(si_values, luma_values):
        prefix_si.append(prefix_si[-1] + si)
        prefix_luma.append(prefix_luma[-1] + luma)
    candidates = []
    last_start = max(0, frame_count - window_frames)
    starts = list(range(0, last_start + 1, step_frames))
    if starts[-1] != last_start:
        starts.append(last_start)
    for start in starts:
        end = start + window_frames
        mean_luma = (prefix_luma[end] - prefix_luma[start]) / window_frames
        if mean_luma < min_luma:
            continue
        mean_si = (prefix_si[end] - prefix_si[start]) / window_frames
        candidates.append((mean_si, mean_luma, start, end))
    selected = []
    for mean_si, mean_luma, start, end in sorted(candidates, reverse=True):
        if any(abs(start - existing[2]) < separation_frames for existing in selected):
            continue
        selected.append((mean_si, mean_luma, start, end, max(si_values[start:end])))
        if len(selected) == count:
            break
    return selected


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "-V",
        "--version",
        action="version",
        version=f"{Path(__file__).name} {__version__}",
    )
    parser.add_argument("--source", required=True)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--mask", required=True)
    parser.add_argument("--parity", required=True)
    parser.add_argument("--source-width", required=True)
    parser.add_argument("--source-height", required=True)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--rate", required=True)
    parser.add_argument("--detail-data", required=True)
    parser.add_argument("--detail-rate", type=float, required=True)
    parser.add_argument("--chain", required=True, help="profile filter chain the reference was measured with")
    args = parser.parse_args()

    entries = []
    with open(args.manifest, newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle, delimiter="\t"):
            with open(row["json"], encoding="utf-8") as metrics_handle:
                data = json.load(metrics_handle)
            frames = data["frames"]
            vmaf = [float(frame["metrics"]["vmaf"]) for frame in frames]
            psnr = [float(frame["metrics"]["psnr_y"]) for frame in frames]
            ssim = [float(frame["metrics"]["float_ssim"]) for frame in frames]
            motion = [float(frame["metrics"]["integer_motion2"]) for frame in frames]
            bins = []
            for bin_index in range(60):
                start = len(vmaf) * bin_index // 60
                end = len(vmaf) * (bin_index + 1) // 60
                if end > start:
                    bins.append(statistics.fmean(vmaf[start:end]))
            entries.append({
                **row,
                "vmaf_mean": statistics.fmean(vmaf),
                "vmaf_min": min(vmaf),
                "vmaf_p1": percentile(vmaf, 0.01),
                "vmaf_p5": percentile(vmaf, 0.05),
                "psnr_mean": statistics.fmean(psnr),
                "ssim_mean": statistics.fmean(ssim),
                "bins": bins,
                "vmaf": vmaf,
                "motion": motion,
            })

    rows = []
    for item in entries:
        gib = int(item["bytes"]) / 1024**3
        rows.append(
            "<tr>"
            f'<td title="{html.escape(item["encoded"])}">{html.escape(item["label"])}</td>'
            f'<td>{gib:.3f} GiB</td><td>{item["vmaf_mean"]:.4f}</td>'
            f'<td>{item["vmaf_p5"]:.4f}</td><td>{item["vmaf_p1"]:.4f}</td>'
            f'<td>{item["vmaf_min"]:.4f}</td><td>{item["ssim_mean"]:.6f}</td>'
            f'<td>{item["psnr_mean"]:.3f} dB</td>'
            f'<td><a href="{html.escape(Path(item["json"]).name)}">JSON</a></td></tr>'
        )

    generated = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    fps = float(Fraction(args.rate))
    detail_si = []
    detail_luma = []
    with open(args.detail_data, newline="", encoding="utf-8") as handle:
        for expected_frame, row in enumerate(csv.DictReader(handle, delimiter="\t")):
            if int(row["frame"]) != expected_frame:
                raise ValueError("detail activity frames are not contiguous from zero")
            detail_si.append(float(row["spatial_information"]))
            detail_luma.append(float(row["mean_luma"]))
    if not entries or not detail_si:
        raise ValueError("detail activity is empty")
    review_file = Path(args.output).parent / "review_sections.tsv"
    pair_summaries = []
    review_rows = []
    motion_rows = []
    detail_rows = []
    with review_file.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle, delimiter="\t", lineterminator="\n")
        writer.writerow([
            "category", "pair", "rank", "start", "duration_seconds", "mean_score",
            "secondary_score", "peak_score", "left_label",
            "right_label", "left_file", "right_file",
        ])
        for pair_number, (left, right) in enumerate(combinations(entries, 2), 1):
            windows, absolute = rank_pair_windows(left, right, fps)
            thresholds = {
                threshold: 100 * sum(value >= threshold for value in absolute) / len(absolute)
                for threshold in (2, 4, 6)
            }
            pair_summaries.append((pair_number, left, right, thresholds))
            for rank, (mean_abs, mean_signed, start, end, peak_abs) in enumerate(windows, 1):
                start_time = format_time(start / fps)
                duration = (end - start) / fps
                writer.writerow([
                    "difference", pair_number, rank, start_time, f"{duration:.3f}", f"{mean_abs:.4f}",
                    f"{mean_signed:.4f}", f"{peak_abs:.4f}", left["label"], right["label"],
                    left["encoded"], right["encoded"],
                ])
                review_rows.append(
                    f"<tr><td>{pair_number}</td><td>{rank}</td><td>{start_time}</td>"
                    f"<td>{mean_abs:.4f}</td><td>{mean_signed:+.4f}</td><td>{peak_abs:.4f}</td></tr>"
                )

        if len(entries) >= 2:
            left, right = entries[0], entries[1]
            for rank, (mean_motion, start, end, peak_motion) in enumerate(
                rank_activity_windows(left["motion"], fps), 1
            ):
                start_time = format_time(start / fps)
                duration = (end - start) / fps
                writer.writerow([
                    "motion", 1, rank, start_time, f"{duration:.3f}", f"{mean_motion:.4f}",
                    "not_applicable", f"{peak_motion:.4f}", left["label"], right["label"],
                    left["encoded"], right["encoded"],
                ])
                motion_rows.append(
                    f"<tr><td>{rank}</td><td>{start_time}</td><td>{mean_motion:.4f}</td>"
                    f"<td>{peak_motion:.4f}</td></tr>"
                )
            for rank, (mean_si, mean_luma, start, end, peak_si) in enumerate(
                rank_detail_windows(detail_si, detail_luma, args.detail_rate), 1
            ):
                start_time = format_time(start / args.detail_rate)
                duration = (end - start) / args.detail_rate
                writer.writerow([
                    "detail", 1, rank, start_time, f"{duration:.3f}", f"{mean_si:.4f}",
                    f"{mean_luma:.4f}", f"{peak_si:.4f}", left["label"], right["label"],
                    left["encoded"], right["encoded"],
                ])
                detail_rows.append(
                    f"<tr><td>{rank}</td><td>{start_time}</td><td>{mean_si:.4f}</td>"
                    f"<td>{mean_luma:.2f}</td><td>{peak_si:.4f}</td></tr>"
                )

    pair_rows = []
    for pair_number, left, right, thresholds in pair_summaries:
        pair_rows.append(
            f"<tr><td>{pair_number}</td><td>{html.escape(left['label'])}</td>"
            f"<td>{html.escape(right['label'])}</td>"
            f"<td>{thresholds[2]:.2f}%</td><td>{thresholds[4]:.2f}%</td>"
            f"<td>{thresholds[6]:.2f}%</td></tr>"
        )
    reviewer = Path(__file__).resolve().parents[1] / "review_full_video_objective_report.sh"
    review_command = f"{shlex.quote(str(reviewer))} {shlex.quote(str(Path(args.output).parent))}"
    motion_review_command = (
        f"{shlex.quote(str(reviewer))} --category motion "
        f"{shlex.quote(str(Path(args.output).parent))}"
    )
    detail_review_command = (
        f"{shlex.quote(str(reviewer))} --category detail "
        f"{shlex.quote(str(Path(args.output).parent))}"
    )
    chain = (
        f"setpts=PTS-STARTPTS,bwdif=mode=1:parity={args.parity}:deint=0,format=yuv420p,"
        f"{args.chain},drawbox bottom {args.mask}px, optional lanczos output scaling"
    )
    document = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Full-video objective quality report</title>
<style>
body{{font:16px/1.45 system-ui,sans-serif;max-width:1200px;margin:2rem auto;padding:0 1rem;color:#202124}}
h1,h2{{line-height:1.2}} code{{overflow-wrap:anywhere}} table{{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}}
th,td{{border:1px solid #bbb;padding:.45rem;text-align:right}} th:first-child,td:first-child{{text-align:left}}
th{{background:#eee}} .note{{background:#f4f7fa;border-left:4px solid #1769aa;padding:.75rem 1rem}}
svg{{width:100%;height:auto;border:1px solid #ccc}} svg text{{font:12px system-ui,sans-serif}} .grid{{stroke:#ddd;stroke-width:1}}
.legend{{display:flex;flex-wrap:wrap;gap:1rem;margin:.5rem 0 2rem}} .legend i{{display:inline-block;width:1rem;height:.25rem;margin-right:.35rem;vertical-align:middle}}
</style></head><body>
<h1>Full-video objective quality report</h1>
<p>Generated {html.escape(generated)} by full_video_objective_report.sh 1.0.0.</p>
<dl><dt>Source DV</dt><dd><code>{html.escape(args.source)}</code></dd>
<dt>Source dimensions</dt><dd>{html.escape(args.source_width)}×{html.escape(args.source_height)}</dd>
<dt>Reference processing</dt><dd><code>{html.escape(chain)}</code></dd>
<dt>Measurement engine</dt><dd><code>{html.escape(args.ffmpeg)}</code>, libvmaf with PSNR and float SSIM features</dd></dl>
<p class="note">The DV file was not changed. It was decoded from frame zero and processed in memory with the current Hi8 filter chain for each measurement. Scores compare compression outputs with that processed reference, not with untreated interlaced DV.</p>
<h2>Summary</h2>
<table><thead><tr><th>Encoded video</th><th>Size</th><th>VMAF mean</th><th>VMAF 5th %ile</th><th>VMAF 1st %ile</th><th>VMAF min</th><th>SSIM mean</th><th>PSNR-Y mean</th><th>Raw data</th></tr></thead>
<tbody>{''.join(rows)}</tbody></table>
<h2>VMAF across the complete video</h2>
<p>Each point is the mean for one-sixtieth of the video. Percentiles and minima above are calculated from every frame.</p>
{svg_plot(entries)}
<h2>Where the encodes differ most</h2>
<p>Differences below are paired frame by frame. Ranked sections are ten-second windows, with starts kept at least 30 seconds apart so the list covers distinct scenes. A positive signed delta means the left file scored higher; ranking uses the absolute difference.</p>
<table><thead><tr><th>Pair</th><th>Left file</th><th>Right file</th><th>Frames Δ≥2</th><th>Frames Δ≥4</th><th>Frames Δ≥6</th></tr></thead><tbody>{''.join(pair_rows)}</tbody></table>
<table><thead><tr><th>Pair</th><th>Rank</th><th>Start</th><th>Mean |ΔVMAF|</th><th>Mean signed Δ</th><th>Peak |ΔVMAF|</th></tr></thead><tbody>{''.join(review_rows)}</tbody></table>
<p>The complete ranked list and source paths are retained in <a href="review_sections.tsv">review_sections.tsv</a>.</p>
<p>Review the ranked sections in labelled side-by-side and animated-wipe views:</p>
<pre><code>{html.escape(review_command)}</code></pre>
<h2>Highest-motion sections</h2>
<p>These ten-second windows have the highest sustained VMAF <code>motion2</code> activity in the processed reference. Ranking window means reduces the influence of isolated scene-cut spikes.</p>
<table><thead><tr><th>Rank</th><th>Start</th><th>Mean motion2</th><th>Peak motion2</th></tr></thead><tbody>{''.join(motion_rows)}</tbody></table>
<pre><code>{html.escape(motion_review_command)}</code></pre>
<h2>Highest-fine-detail sections</h2>
<p>These windows rank highest by FFmpeg SI spatial edge activity after the current Hi8 filters. Windows with mean studio-range luma below 55 are excluded so dark grain does not dominate.</p>
<table><thead><tr><th>Rank</th><th>Start</th><th>Mean SI</th><th>Mean luma</th><th>Peak SI</th></tr></thead><tbody>{''.join(detail_rows)}</tbody></table>
<pre><code>{html.escape(detail_review_command)}</code></pre>
<h2>Interpretation</h2>
<p>Compare candidates within this report. Higher VMAF, SSIM, and PSNR are closer to the processed reference. The low-percentile columns expose localized weak sections that a whole-video mean can hide. Visual review remains necessary: these metrics do not decide whether a difference is visible or whether retained tape texture is desirable.</p>
</body></html>"""
    Path(args.output).write_text(document, encoding="utf-8")


if __name__ == "__main__":
    main()
