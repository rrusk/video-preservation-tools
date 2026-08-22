#!/usr/bin/env python3
"""Cross-check translated MPG chapter marks against their source DV scene cuts.

The input is a directory containing ``*.annotations/chapter_seed_record.json``
files (or one such record). A mark is automatically verified only when its
source DV mark and translated MPG mark both sit on detected scene cuts.
Everything else is retained for manual review; non-cut DV marks are never
declared wrong because their placement may be editorial rather than visual,
except where a placement record shows how the mark was derived.

"On the cut" is what a player makes of it. mpv shows the first frame at or
after the mark (allowing a few milliseconds), so a mark sits on a cut when it
is at the cut frame's own timestamp or up to half a frame before it: half a
frame, because the 60 fps distribution copy turns each frame into two, and a
mark earlier than that lands on the last picture of the old scene. A mark
more than ~5 ms after the timestamp shows the next frame instead. There is no
wider "near" acceptance: a mark one to four frames from its cut is off it, and
a class that accepted those silently is how a whole collection of marks came
to be late without anyone being told.

This tool is read-only. It writes a JSON report and a compact manual-review TSV.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent / "libexec"))
import cut_scan  # noqa: E402

__version__ = "1.0.0"

# The status of the one row a record gets in the manual TSV when the audit
# flags none of its chapters; review_translated_chapter_cuts.py reads it.
NOTHING_FLAGGED = "nothing-flagged"
# A mark sits on its cut when cut - ON_CUT_BEFORE < mark <= cut + ON_CUT_AFTER,
# in frames. After: mpv's seek tolerance, ~5 ms. Before: half a frame, the
# last position that still lands on the cut's first field-rate picture.
ON_CUT_BEFORE = 0.5
ON_CUT_AFTER = 0.15
REQUIRED_TOOLS = ("ffmpeg", "ffprobe")


def load_json(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read {path}: {error}") from error


def read_marks(path):
    rows = []
    try:
        with path.open(encoding="utf-8") as handle:
            if not next(handle, "").startswith("dv_secs"):
                raise ValueError(f"invalid chapters header: {path}")
            for line in handle:
                if not line.strip():
                    continue
                parts = line.rstrip("\n").split("\t", 2)
                if len(parts) != 3:
                    raise ValueError(f"invalid chapter row in {path}: {line.rstrip()}")
                rows.append((float(parts[0]), parts[2]))
    except OSError as error:
        raise ValueError(f"cannot read {path}: {error}") from error
    return rows


def source_media(chapters_path):
    annotations = chapters_path.parent
    if not annotations.name.endswith(".annotations"):
        raise ValueError(f"source is not in a .annotations directory: {chapters_path}")
    stem = annotations.name[:-len(".annotations")]
    candidates = [p for p in annotations.parent.glob(stem + ".*")
                  if p.is_file() and p.suffix.lower() in
                  (".dv", ".mpg", ".mpeg", ".mkv", ".mp4", ".avi")]
    dv_candidates = [path for path in candidates if path.suffix.lower() == ".dv"]
    if len(dv_candidates) == 1:
        return dv_candidates[0]
    if len(dv_candidates) > 1:
        raise ValueError(f"expected one DV source for {annotations}, found {len(dv_candidates)}")
    if len(candidates) != 1:
        raise ValueError(f"expected one media file for {annotations}, found {len(candidates)}")
    return candidates[0]


def read_placements(record_dir):
    """{chapter: placement row} from chapter_placement.json, if any."""
    path = record_dir / "chapter_placement.json"
    if not path.is_file():
        return {}
    data = load_json(path)
    return {row["chapter"]: row for row in data.get("chapters", [])
            if isinstance(row, dict) and "chapter" in row}


def current_placement(placed, dv_mark, mpg_mark):
    """(placement row, note): the row when it describes the marks now on file.

    Placement wrote the mark it resolved and left an unresolved one as it
    found it, so a row whose marks differ from the set describes some earlier
    mark -- the set was edited, restored from a backup, or re-seeded since --
    and says nothing about how the current mark was derived. The row is then
    withheld and the note says so, for the reviewer's benefit.
    """
    if not placed:
        return None, None
    expected = placed.get("mark") if placed.get("resolved") else placed.get("from")
    if (expected is None or placed.get("dv_mark") is None
            or abs(expected - mpg_mark) > 1e-6 or abs(placed["dv_mark"] - dv_mark) > 1e-6):
        where = "" if expected is None else f" (placed at {hms(expected)})"
        return None, f"placement record does not describe the current mark{where}"
    return placed, None


def find_records(value):
    if value.is_file():
        return value.resolve().parent.parent, [value]
    return value, sorted(value.glob("**/*.annotations/chapter_seed_record.json"))


def record_name(path, root):
    """The record's name in the report: its .annotations directory relative to
    the audited root, without the suffix. Two recordings with one stem in
    different directories keep separate names, and the review wrapper resolves
    the name under the same root."""
    annotations = path.parent.resolve()
    try:
        relative = annotations.relative_to(root.resolve())
    except ValueError:
        relative = Path(annotations.name)
    return relative.as_posix()[:-len(".annotations")]


def hms(seconds):
    return "%02d:%02d:%06.3f" % (seconds // 3600, seconds // 60 % 60, seconds % 60)


def on_cut(mark, cut, fps):
    delta = (mark - cut) * fps
    return -ON_CUT_BEFORE < delta <= ON_CUT_AFTER


def nearest_cut(cuts, mark, fps, args):
    near = [cut for cut in cuts if abs(cut - mark) <= args.span]
    if not near:
        return None, [], False
    cut = min(near, key=lambda value: abs(value - mark))
    return cut, near, on_cut(mark, cut, fps)


def audit_mark(job, args, scans):
    (record, number, title, dv_media, mpg_media,
     dv_mark, mpg_mark, dv_fps, mpg_fps, placed) = job
    base = {"record": record, "chapter": number, "title": title,
            "dv_mark": dv_mark, "mpg_mark": mpg_mark}
    if mpg_mark <= 1.5 / mpg_fps:
        # A first mark at the file's start is the start; there is no picture
        # to check it against and nothing a reviewer could move it to.
        return dict(base, status="boundary", manual_reason=None)
    for media in (dv_media, mpg_media):
        if scans[str(media)]["error"]:
            return dict(base, status="error", manual_reason=scans[str(media)]["error"])
    dv_cut, dv_candidates, dv_on = nearest_cut(
        scans[str(dv_media)]["cuts"], dv_mark, dv_fps, args)
    mpg_cut, mpg_candidates, mpg_on = nearest_cut(
        scans[str(mpg_media)]["cuts"], mpg_mark, mpg_fps, args)
    result = dict(base, **{
        "dv_cut": dv_cut,
        "dv_delta_frames": None if dv_cut is None else round((dv_cut - dv_mark) * dv_fps, 3),
        "mpg_cut": mpg_cut,
        "mpg_delta_frames": None if mpg_cut is None else round((mpg_cut - mpg_mark) * mpg_fps, 3),
        "dv_candidate_count": len(dv_candidates),
        "mpg_candidate_count": len(mpg_candidates),
    })
    placed, stale = current_placement(placed, dv_mark, mpg_mark)
    if stale:
        result["placement_stale"] = True
    if not dv_on:
        # A non-cut mark cannot be checked against the picture, but a placement
        # record can say how it was derived: an offset measured from the cuts
        # on both sides of it is as exact as a cut of its own.
        if placed and placed.get("method") == "offset" and placed.get("resolved"):
            reason = None
            if placed.get("confidence") == "low":
                reason = "placed by a measured offset the picture could not confirm"
            return dict(result, status="placed-non-cut", manual_reason=reason,
                        placement=placed.get("offset_frames"))
        if placed and not placed.get("resolved"):
            # The placement could not decide; its candidates are what the
            # reviewer needs in front of them, with the DV mark to compare.
            candidates = "; ".join(
                f"offset {c['offset_frames']:+d} -> {hms(c['mark'])}"
                for c in placed.get("candidates", []) if c.get("offset_frames") is not None)
            reason = "placement unresolved" + (f": {candidates}" if candidates else "")
            if placed.get("note"):
                reason += f" ({placed['note']})"
            return dict(result, status="dv-non-cut", manual_reason=reason)
        reason = "source DV mark is not on a detected cut"
        if stale:
            reason += f"; {stale}"
        return dict(result, status="dv-non-cut", manual_reason=reason)
    if mpg_on:
        if placed and placed.get("confidence") == "low":
            return dict(result, status="verified-cut",
                        manual_reason="placed on a cut the picture could not confirm")
        return dict(result, status="verified-cut", manual_reason=None)
    if mpg_cut is not None:
        delta = (mpg_mark - mpg_cut) * mpg_fps
        return dict(result, status="off-cut",
                    manual_reason=f"MPG mark is {delta:+.2f} frames from its cut")

    # A wider second pass distinguishes a shifted candidate from no detectable
    # MPG cut. It is diagnostic only: neither result is applied automatically.
    wide = [cut for cut in scans[str(mpg_media)]["cuts"]
            if abs(cut - mpg_mark) <= args.wide_span]
    if wide:
        cut = min(wide, key=lambda value: abs(value - mpg_mark))
        return dict(result, status="likely-shifted", mpg_cut=cut,
                    mpg_delta_frames=round((cut - mpg_mark) * mpg_fps, 3),
                    manual_reason="DV is on a cut; nearest MPG cut is displaced")
    return dict(result, status="mpg-no-cut",
                manual_reason="DV is on a cut; no MPG cut was detected nearby")


def scan_media(item, args):
    media, fps, ranges = item
    try:
        cuts, window_count = cut_scan.cuts_in_ranges(
            media, ranges, threshold=args.threshold, lead=args.lead, fps=fps)
        return media, {"cuts": cuts, "windows": window_count, "error": None}
    except cut_scan.CutScanError as error:
        return media, {"cuts": [], "windows": 0, "error": str(error)}


def prepare_record(path, root, args):
    data = load_json(path)
    source_path = Path(data.get("dv_chapters_source", ""))
    mpg = Path(data.get("mpg_file", ""))
    target_path = path.parent / "chapters_raw.tsv"
    if not source_path.is_file() or not mpg.is_file() or not target_path.is_file():
        raise ValueError(f"record refers to missing source, MPG, or seeded chapters: {path}")
    expected_annotations = mpg.parent / (mpg.stem + ".annotations")
    if path.parent.resolve() != expected_annotations.resolve():
        return None, [], {
            "record": str(path),
            "reason": f"record is not beside its referenced MPG ({mpg})",
        }
    dv = source_media(source_path)
    source = read_marks(source_path)
    target = read_marks(target_path)
    span = data.get("dv_span_secs")
    if span:
        start, end = map(float, span)
        source = [(secs, title) for secs, title in source
                  if start - 0.050 <= secs < end]
    if len(source) != len(target):
        raise ValueError(f"chapter count differs for {path}: DV {len(source)}, MPG {len(target)}")
    jobs = []
    name = record_name(path, root)
    placements = read_placements(path.parent)
    dv_num, dv_den = cut_scan.frame_rate(str(dv))
    mpg_num, mpg_den = cut_scan.frame_rate(str(mpg))
    for number, ((dv_mark, dv_title), (mpg_mark, mpg_title)) in enumerate(zip(source, target), 1):
        if dv_title != mpg_title:
            raise ValueError(f"chapter {number} title differs for {path}: {dv_title!r} != {mpg_title!r}")
        jobs.append((name, number, dv_title, dv, mpg, dv_mark, mpg_mark,
                     dv_num / dv_den, mpg_num / mpg_den, placements.get(number)))
    return {"record": str(path), "name": name, "dv_media": str(dv), "mpg_media": str(mpg),
            "review_status": data.get("review_status"), "chapter_count": len(jobs),
            "placement_record": bool(placements)}, jobs, None


def add_verification_sample(results, rate):
    if rate <= 0:
        return
    by_record = {}
    for row in results:
        if row["status"] == "verified-cut":
            by_record.setdefault(row["record"], []).append(row)
    for rows in by_record.values():
        count = max(1, round(len(rows) * rate))
        chosen = {round(i * (len(rows) - 1) / max(1, count - 1)) for i in range(count)}
        for index in chosen:
            rows[index]["manual_reason"] = "verification sample"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("records", type=Path,
                        help="chapter_seed_record.json or directory containing MPG annotations")
    parser.add_argument("--json", type=Path, required=True, dest="json_output")
    parser.add_argument("--manual-tsv", type=Path,
                        help="manual-review TSV (default: JSON path with .manual.tsv suffix)")
    parser.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1))
    parser.add_argument("--sample-rate", type=float, default=0.10,
                        help="fraction of verified cuts retained as a manual control sample")
    parser.add_argument("--span", type=float, default=3.0)
    parser.add_argument("--wide-span", type=float, default=8.0)
    parser.add_argument("--threshold", type=float, default=cut_scan.DEFAULT_THRESHOLD)
    parser.add_argument("--lead", type=float, default=cut_scan.DEFAULT_LEAD)
    parser.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    args = parser.parse_args()
    if args.jobs < 1 or not 0 <= args.sample_rate <= 1:
        parser.error("--jobs must be positive and --sample-rate must be between 0 and 1")
    for command in REQUIRED_TOOLS:
        if shutil.which(command) is None:
            parser.error(f"{command} not found (sudo apt install ffmpeg)")
    root, records = find_records(args.records)
    if not records:
        parser.error(f"no chapter_seed_record.json files found under {args.records}")

    metadata, jobs, errors, skipped = [], [], [], []
    for path in records:
        try:
            row, record_jobs, skip = prepare_record(path, root, args)
            if skip:
                skipped.append(skip)
                continue
            metadata.append(row)
            jobs.extend(record_jobs)
        except ValueError as error:
            errors.append(str(error))
    scan_requests = {}
    for job in jobs:
        (_record, _number, _title, dv_media, mpg_media,
         dv_mark, mpg_mark, dv_fps, mpg_fps, _placed) = job
        if mpg_mark <= 1.5 / mpg_fps:
            continue
        dv_key, mpg_key = str(dv_media), str(mpg_media)
        scan_requests.setdefault(dv_key, {"fps": dv_fps, "ranges": []})["ranges"].append(
            (dv_mark - args.span, dv_mark + args.span))
        scan_requests.setdefault(mpg_key, {"fps": mpg_fps, "ranges": []})["ranges"].append(
            (mpg_mark - args.wide_span, mpg_mark + args.wide_span))
    scan_items = [(media, request["fps"], request["ranges"])
                  for media, request in scan_requests.items()]
    scans = {}
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        pending = [executor.submit(scan_media, item, args) for item in scan_items]
        for future in as_completed(pending):
            media, scan = future.result()
            scans[media] = scan
    results = [audit_mark(job, args, scans) for job in jobs]
    results.sort(key=lambda row: (row["record"], row["chapter"]))
    add_verification_sample(results, args.sample_rate)
    counts = {}
    for row in results:
        counts[row["status"]] = counts.get(row["status"], 0) + 1
    manual = [row for row in results if row.get("manual_reason")]
    # A record with nothing to inspect still needs its review recorded: one
    # row says the audit flagged nothing, and the review wrapper marks the
    # set REVIEWED from it without opening the viewer.
    queued = {row["record"] for row in manual}
    cleared = sorted(meta["name"] for meta in metadata if meta["name"] not in queued)
    scan_summary = {"media_count": len(scans),
                    "ffmpeg_invocations": len(scans),
                    "merged_window_count": sum(scan["windows"] for scan in scans.values())}
    report = {"read_only": True, "records": metadata, "skipped_records": skipped,
              "results": results,
              "counts": counts, "manual_review_count": len(manual), "errors": errors,
              "scan_summary": scan_summary,
              "settings": {"on_cut_before_frames": ON_CUT_BEFORE,
                           "on_cut_after_frames": ON_CUT_AFTER,
                           "threshold": args.threshold, "sample_rate": args.sample_rate}}
    args.json_output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    manual_path = args.manual_tsv or args.json_output.with_suffix(".manual.tsv")
    with manual_path.open("w", encoding="utf-8") as handle:
        handle.write("record\tchapter\tstatus\tdv_mark\tmpg_mark\tmpg_delta_frames\ttitle\treason\n")
        for row in manual:
            delta = "" if row.get("mpg_delta_frames") is None else str(row["mpg_delta_frames"])
            handle.write(f"{row['record']}\t{row['chapter']}\t{row['status']}\t"
                         f"{row['dv_mark']:.6f}\t{row['mpg_mark']:.6f}\t{delta}\t"
                         f"{row['title']}\t{row['manual_reason']}\n")
        for name in cleared:
            handle.write(f"{name}\t0\t{NOTHING_FLAGGED}\t0.000000\t0.000000\t\t\t"
                         f"the audit flagged nothing\n")
    print(f"Audited {len(results)} chapters in {len(metadata)} record(s): "
          + ", ".join(f"{value} {key}" for key, value in sorted(counts.items())))
    print(f"Scene scans: {scan_summary['ffmpeg_invocations']} ffmpeg invocation(s), "
          f"{scan_summary['merged_window_count']} merged window(s)")
    print(f"Manual review: {len(manual)} chapter(s) -> {manual_path}")
    if cleared:
        print(f"Nothing flagged: {len(cleared)} record(s), listed for the review wrapper "
              f"to mark REVIEWED")
    for skip in skipped:
        print(f"[INFO] Skipped relocated record: {skip['record']} ({skip['reason']})")
    if errors:
        for error in errors:
            print(f"[ERROR] {error}", file=sys.stderr)
    raise SystemExit(1 if errors or counts.get("error") else 0)


if __name__ == "__main__":
    main()
