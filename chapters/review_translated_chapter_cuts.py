#!/usr/bin/env python3
"""Review a paired cut-audit queue directly in the chapter-aware MPG editor.

Rows are grouped by MPG. For each incomplete MPG this prints only the chapters
that need attention, launches ``chapters.sh viewer-edit`` so marks can be moved
in place, then asks whether that MPG's queue is complete. Confirmed files are
stored in a progress JSON, making the workflow resumable.

An MPG the audit flagged nothing on -- its own "nothing flagged" row, or only
control-sample rows when samples are left out -- has nothing to inspect: it
is recorded complete and its seed marked REVIEWED without opening the viewer.
"""
from __future__ import annotations

import argparse
import csv
import datetime
import json
import os
from pathlib import Path
import subprocess
import sys

__version__ = "1.0.0"

# The status of audit_translated_chapter_cuts.py's one row for a record it
# flagged nothing on.
NOTHING_FLAGGED = "nothing-flagged"


def hms(seconds):
    return "%02d:%02d:%06.3f" % (seconds // 3600, seconds // 60 % 60, seconds % 60)


def media_for(root, record):
    found = [path for suffix in (".mpg", ".mpeg", ".mp4", ".mkv")
             if (path := root / (record + suffix)).is_file()]
    if len(found) != 1:
        raise ValueError(f"expected one media file for {record!r} under {root}, found {len(found)}")
    return found[0]


def load_progress(path):
    if not path.exists():
        return {"version": 1, "completed": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read progress file {path}: {error}") from error
    if not isinstance(data.get("completed"), dict):
        raise ValueError(f"invalid progress file: {path}")
    return data


def save_progress(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name("." + path.name + ".tmp")
    temporary.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def mark_seed_reviewed(media, completion, manual_tsv):
    seed = media.parent / (media.stem + ".annotations") / "chapter_seed_record.json"
    if not seed.is_file():
        raise ValueError(f"chapter seed record not found: {seed}")
    try:
        data = json.loads(seed.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read chapter seed record {seed}: {error}") from error
    referenced = Path(data.get("mpg_file", ""))
    if not referenced.is_file() or referenced.resolve() != media.resolve():
        raise ValueError(f"seed record does not refer to reviewed media {media}: {seed}")
    data["review_status"] = "REVIEWED"
    data["reviewed_at"] = completion["reviewed_at"]
    data["review_method"] = "translated-chapter-cut-audit"
    data["reviewed_manual_tsv"] = str(manual_tsv.resolve())
    temporary = seed.with_name("." + seed.name + ".tmp")
    temporary.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.chmod(temporary, seed.stat().st_mode)
    temporary.replace(seed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manual_tsv", type=Path,
                        help="manual TSV written by audit_translated_chapter_cuts.py")
    parser.add_argument("--media-root", type=Path,
                        help="media directory (default: directory containing the TSV)")
    parser.add_argument("--progress", type=Path,
                        help="progress JSON (default: <manual TSV stem>.progress.json)")
    parser.add_argument("--include-samples", action="store_true",
                        help="also review rows retained only as verification samples")
    parser.add_argument("--only", action="append", default=[], metavar="RECORD",
                        help="review only this media stem; repeatable")
    parser.add_argument("--from", dest="from_record", metavar="RECORD",
                        help="begin at this media stem in sorted order")
    parser.add_argument("--redo", action="store_true",
                        help="include files already marked complete without erasing progress")
    parser.add_argument("--sync-reviewed-status", action="store_true",
                        help="mark completed seed records REVIEWED, report and skip incomplete ones, then exit")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    args = parser.parse_args()
    if not args.manual_tsv.is_file():
        parser.error(f"manual TSV not found: {args.manual_tsv}")
    if not args.dry_run and not args.sync_reviewed_status and not sys.stdin.isatty():
        parser.error("interactive review requires a terminal (use --dry-run to inspect)")
    media_root = args.media_root or args.manual_tsv.parent
    progress_path = args.progress or args.manual_tsv.with_suffix(".progress.json")
    viewer = Path(__file__).resolve().parent / "chapters.sh"

    grouped, seen = {}, set()
    with args.manual_tsv.open(encoding="utf-8", newline="") as handle:
        reader = csv.DictReader(handle, delimiter="\t")
        required = {"record", "chapter", "status", "mpg_mark",
                    "mpg_delta_frames", "title", "reason"}
        if not reader.fieldnames or not required.issubset(reader.fieldnames):
            parser.error("manual TSV lacks required audit columns")
        for row in reader:
            seen.add(row["record"])
            if row["status"] == NOTHING_FLAGGED:
                continue
            if row["reason"] == "verification sample" and not args.include_samples:
                continue
            grouped.setdefault(row["record"], []).append(row)
    # Nothing flagged, or only control samples left out: nothing to inspect.
    cleared = seen - set(grouped)
    try:
        progress = load_progress(progress_path)
    except ValueError as error:
        parser.error(str(error))
    # --only and --from choose among every record in the queue, those with
    # chapters to inspect and those with none alike, before they are split.
    names = sorted(set(grouped) | cleared)
    if args.only:
        wanted = set(args.only)
        missing = wanted - set(names)
        if missing:
            parser.error("requested record(s) not present in review queue: " + ", ".join(sorted(missing)))
        names = [name for name in names if name in wanted]
    if args.from_record:
        if args.from_record not in names:
            parser.error(f"--from record is not in the selected review queue: {args.from_record}")
        names = names[names.index(args.from_record):]
    cleared = {name for name in names if name in cleared}
    names = [name for name in names if name in grouped]

    def settle_cleared(again):
        """Record complete, and mark REVIEWED, each MPG with nothing to inspect.
        `again` marks those already recorded complete too."""
        settled = 0
        for name in sorted(cleared):
            if name in progress["completed"] and not again:
                continue
            if args.dry_run:
                print(f"Would mark REVIEWED (the audit flagged nothing): {name}")
                continue
            completion = progress["completed"].get(name) or {
                "reviewed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
                "chapters": [], "manual_tsv": str(args.manual_tsv.resolve()), "nothing_flagged": True}
            progress["completed"][name] = completion
            save_progress(progress_path, progress)
            try:
                mark_seed_reviewed(media_for(media_root, name), completion, args.manual_tsv)
            except ValueError as error:
                print(f"[SKIP] {name}: nothing was flagged, but the seed status could not be "
                      f"updated: {error}", file=sys.stderr)
                continue
            settled += 1
            print(f"[REVIEWED] {name}: the audit flagged nothing")
        return settled

    if args.sync_reviewed_status:
        synced = settle_cleared(True)
        skipped = 0
        for name in names:
            completion = progress["completed"].get(name)
            if not completion:
                print(f"[SKIP] incomplete review queue: {name}", file=sys.stderr)
                skipped += 1
                continue
            expected = sorted(int(row["chapter"]) for row in grouped[name])
            recorded = sorted(completion.get("chapters", []))
            if recorded != expected:
                print(f"[SKIP] completed chapter list does not match current queue: {name}",
                      file=sys.stderr)
                skipped += 1
                continue
            try:
                mark_seed_reviewed(media_for(media_root, name), completion, args.manual_tsv)
            except ValueError as error:
                print(f"[SKIP] {name}: {error}", file=sys.stderr)
                skipped += 1
                continue
            synced += 1
            print(f"[REVIEWED] {name}")
        print(f"Synchronized {synced} chapter seed record(s); skipped {skipped} "
              f"from {progress_path}")
        return
    settle_cleared(args.redo)
    if not args.redo:
        names = [name for name in names if name not in progress["completed"]]
    if not names:
        print(f"[INFO] no incomplete MPG review queues; progress: {progress_path}")
        return

    for position, name in enumerate(names, 1):
        try:
            media = media_for(media_root, name)
        except ValueError as error:
            parser.error(str(error))
        rows = sorted(grouped[name], key=lambda row: int(row["chapter"]))
        print("\n" + "=" * 72)
        print(f"[{position}/{len(names)}] {name} — {len(rows)} chapter(s) to inspect")
        print(f"{'ch':>4} {'mark':>11} {'cut delta':>10} {'DV mark':>12} {'status':<14} title")
        for row in rows:
            delta = (row["mpg_delta_frames"] + "f") if row["mpg_delta_frames"] else "—"
            status = {"boundary": "file boundary", "dv-non-cut": "DV non-cut",
                      "off-cut": "off its cut", "mpg-no-cut": "no MPG cut",
                      "likely-shifted": "shifted cut"}.get(row["status"], row["status"])
            print(f"{int(row['chapter']):4d} {float(row['mpg_mark']):11.3f} "
                  f"{delta:>10} {hms(float(row['dv_mark'])):>12} {status:<14} {row['title']}")
            # The audit's reason is the reviewer's brief: for an unresolved
            # placement it names the candidate positions to choose between.
            if row.get("reason"):
                print(f"{'':>4} {row['reason']}")
        command = [str(viewer), "viewer-edit", str(media)]
        if args.dry_run:
            print("Would run: " + " ".join(repr(part) for part in command))
            continue
        print("\nIn the chapter picker, inspect the chapter numbers listed above.")
        print("Inside mpv: ,/. step frames; m moves the current chapter; q returns to the picker.")
        print("Close the picker after all listed chapters for this MPG are settled.")
        result = subprocess.run(command)
        if result.returncode:
            print(f"[WARN] viewer exited {result.returncode}; progress was not recorded",
                  file=sys.stderr)
            answer = input("Retry this MPG now? [y/N/q]: ").strip().lower()
            if answer == "q":
                break
            if answer in ("y", "yes"):
                result = subprocess.run(command)
                if result.returncode:
                    print(f"[WARN] viewer again exited {result.returncode}; leaving this MPG incomplete",
                          file=sys.stderr)
                    continue
            else:
                continue
        answer = input("Are all listed chapters for this MPG now reviewed? [y/N/q]: ").strip().lower()
        if answer == "q":
            break
        if answer not in ("y", "yes"):
            print("Not marked complete; it will be offered again next run.")
            continue
        completion = {
            "reviewed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
            "chapters": [int(row["chapter"]) for row in rows],
            "manual_tsv": str(args.manual_tsv.resolve()),
        }
        progress["completed"][name] = completion
        save_progress(progress_path, progress)
        print(f"Saved review progress: {progress_path}")
        try:
            mark_seed_reviewed(media, completion, args.manual_tsv)
        except ValueError as error:
            print(f"[WARN] Review is safely recorded, but the seed status could not be "
                  f"updated: {error}", file=sys.stderr)
            print("[WARN] Repair it later with --sync-reviewed-status.", file=sys.stderr)
        else:
            print("Marked seed REVIEWED.")
    remaining = len(set(grouped) - set(progress["completed"]))
    print(f"\nReview progress: {len(progress['completed'])} complete, {remaining} remaining")


if __name__ == "__main__":
    main()
