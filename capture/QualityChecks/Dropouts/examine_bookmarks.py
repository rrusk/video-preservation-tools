#!/usr/bin/env python3
"""
examine_bookmarks.py - Replay bookmarked defect positions against the ORIGINAL
    source files (DV by default) using view_dropout.sh.

Bookmarks recorded while reviewing the derived .mkv outputs (see
view_dropout.sh, the 'b' key) are written to a TSV with an absolute position.
Because the derived output and its DV source share the same timeline, the same
timestamp locates the defect in the DV -- which is where it can actually be
fixed so future derived encodes inherit the fix. This tool reads that TSV and
opens each bookmarked spot in the DV, centred and slowed so a one- or two-frame
glitch is easy to step onto.

DV files are matched to each bookmark by tape identity (the first two YYYYMMDD
tokens of the filename), so the derived name maps to the right capture even
when suffixes differ. Override with --dv to force a single file, or --dv-dir to
point at the capture directory (default: the parent of the bookmark's
.../enhanced/ folder).

Duplicate bookmarks (same target file + position) are collapsed, so re-runs and
double 'b' presses don't replay the same frame twice.

Usage:
    examine_bookmarks.py --tsv dropout_bookmarks.tsv
    examine_bookmarks.py --tsv dropout_bookmarks.tsv --tape 19950802-19950810
    examine_bookmarks.py --tsv dropout_bookmarks.tsv --target enhanced
    examine_bookmarks.py --tsv dropout_bookmarks.tsv --dv /path/to/one.dv \\
        --duration 12 --speed 0.25

Checking the 2008 DVD (was the tape already bad then?):
    First align each DV/DVD pair once with dual_compare.sh (it extracts the
    DVD .mpg and writes alignment.json). Then:
    examine_bookmarks.py --tsv dropout_bookmarks.tsv --target dvd
    examine_bookmarks.py --tsv dropout_bookmarks.tsv --target dvd \\
        --alignment ~/VideoPreservation/non-ai/<run-id>/alignment.json

Options:
    --tsv PATH            Bookmark TSV to read (required)
    --target {dv,enhanced,dvd}  DV source (default), derived file, or 2008 DVD
    --dv PATH             Force this single DV file for every bookmark
    --dv-dir DIR          Directory of .dv files (default: parent of .../enhanced/)
    --alignment PATH      alignment.json for the dvd target (single pair)
    --alignment-dir DIR   Scan compare_*/alignment.json under the common root
    --dvd-side {auto,left,right}  Which alignment side is the DVD (default: auto)
    --view-dropout PATH   Path to view_dropout.sh (default: alongside this script)
    --duration SECONDS    Centred window length per spot (default: 10)
    --speed RATE          Playback speed; e.g. 0.5, 0.25 (default: 0.5)
    --no-slow             Play at normal speed instead of --speed
    --tape KEY            Only spots whose tape matches KEY (e.g. 19950802-19950810)
    --type TYPE           Only spots whose nearest event type matches (e.g. spike)
    --filter TEXT         Only rows containing TEXT (label/source/note)
    --list                Print the resolved spots and exit (no playback)

For the dvd target the bookmark position (DV timeline) is shifted by the
alignment offset to locate the same content in the DVD .mpg. find_offset.sh
defines offset = LEFT - RIGHT, so the sign depends on which side the DV was
passed to dual_compare.sh; this is handled automatically. The alignment is
coarse, so the centred, slowed window is sized to absorb a few seconds of
drift -- enough to confirm whether the defect was already present in 2008.
"""

import argparse
import csv
import json
import os
import pathlib
import re
import subprocess
import sys

__version__ = "1.0.0"

_RE_DATE = re.compile(r"(\d{8})")


def tape_key(name):
    """First two YYYYMMDD tokens identify the tape."""
    dates = _RE_DATE.findall(name)
    return tuple(dates[:2]) if len(dates) >= 2 else (name,)


def tape_key_str(key):
    return "-".join(key) if len(key) == 2 else str(key[0])


def build_dv_map(dv_dir):
    """Map tape_key -> .dv path for every .dv in dv_dir."""
    dv_map = {}
    for p in sorted(dv_dir.glob("*.dv")):
        dv_map.setdefault(tape_key(p.name), p)
    return dv_map


def fmt_tc(secs):
    """Seconds -> HH:MM:SS.mmm."""
    if secs < 0:
        secs = 0.0
    h = int(secs // 3600)
    m = int((secs % 3600) // 60)
    s = secs - h * 3600 - m * 60
    return f"{h:02d}:{m:02d}:{s:06.3f}"


def load_alignments(align_file, align_dir):
    """Return {tape_key: alignment_dict} from one file or a scan of *dir*/
    compare_*/alignment.json. When a tape has several, the newest (by
    'aligned_at') wins. Keyed by the tape of BOTH left and right files so the
    bookmark's tape matches regardless of which side the DV was passed on."""
    files = []
    if align_file:
        files = [pathlib.Path(align_file)]
    else:
        preservation_root = pathlib.Path(os.environ.get(
            "VIDEO_PRESERVATION_ROOT",
            pathlib.Path.home() / "VideoPreservation"))
        base = (pathlib.Path(align_dir) if align_dir else
                preservation_root / "work" / "comparisons")
        if base.is_dir():
            files = sorted(base.glob("*/alignment.json")) + \
                sorted(base.glob("alignment.json"))

    by_key = {}
    for fp in files:
        try:
            data = json.loads(fp.read_text())
        except (OSError, ValueError):
            continue
        data["_path"] = str(fp)
        stamp = data.get("aligned_at", "")
        for side in ("left_file", "right_file"):
            name = data.get(side)
            if not name:
                continue
            key = tape_key(pathlib.Path(name).name)
            prev = by_key.get(key)
            if prev is None or stamp > prev.get("aligned_at", ""):
                by_key[key] = data
    return by_key


def resolve_dvd(alignment, dvd_side):
    """Given an alignment dict, return (dvd_mpg_path, offset_sign) where the DVD
    position is dv_pos + offset_sign * offset. find_offset.sh defines
    offset = LEFT - RIGHT, so LEFT = RIGHT + offset:
      - DVD on the left  (DV on right): DVD = DV + offset  -> sign +1
      - DVD on the right (DV on left):  DVD = DV - offset  -> sign -1
    """
    left = alignment.get("left_file", "")
    right = alignment.get("right_file", "")

    def is_mpg(p):
        return p.lower().endswith(".mpg")

    if dvd_side == "left":
        dvd, sign = left, +1
    elif dvd_side == "right":
        dvd, sign = right, -1
    elif is_mpg(left) and not is_mpg(right):
        dvd, sign = left, +1          # DVD is left, DV is right side
    elif is_mpg(right) and not is_mpg(left):
        dvd, sign = right, -1         # DVD is right, DV is left side
    else:
        # Fall back to a name hint ("DVD" in the basename); default DVD=left.
        if "dvd" in pathlib.Path(right).name.lower() \
                and "dvd" not in pathlib.Path(left).name.lower():
            dvd, sign = right, -1
        else:
            dvd, sign = left, +1
    return pathlib.Path(dvd), sign


def offset_at(alignment, dv_secs):
    """Offset to apply at dv_secs. Uses piecewise-linear interpolation over
    offset_points (by their 'secs') when >= 2 are present; otherwise the scalar
    'offset'. The points' timeline differs from the DV timeline by ~offset,
    which is negligible against drift spanning minutes -- good enough for
    locating the same area."""
    pts = alignment.get("offset_points") or []
    pts = [(float(p["secs"]), float(p["offset"]))
           for p in pts if "secs" in p and "offset" in p]
    if len(pts) < 2:
        return float(alignment.get("offset", 0.0))
    pts.sort()
    if dv_secs <= pts[0][0]:
        return pts[0][1]
    if dv_secs >= pts[-1][0]:
        return pts[-1][1]
    for (s0, o0), (s1, o1) in zip(pts, pts[1:]):
        if s0 <= dv_secs <= s1:
            frac = (dv_secs - s0) / (s1 - s0) if s1 != s0 else 0.0
            return o0 + frac * (o1 - o0)
    return pts[-1][1]


def main():
    parser = argparse.ArgumentParser(
        description="Replay bookmarked positions against the DV source.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("--tsv", required=True, help="Bookmark TSV to read")
    parser.add_argument("--target", choices=["dv", "enhanced", "dvd"],
                        default="dv",
                        help="View the DV source (default), the derived file, "
                             "or the 2008 DVD .mpg (--target dvd)")
    parser.add_argument("--dv", default=None,
                        help="Force this single DV file for every bookmark")
    parser.add_argument("--dv-dir", default=None,
                        help="Directory of .dv files "
                             "(default: parent of .../enhanced/)")
    parser.add_argument("--view-dropout", default=None,
                        help="Path to view_dropout.sh "
                             "(default: alongside this script)")
    parser.add_argument("--alignment", default=None,
                        help="alignment.json for the dvd target (single pair). "
                             "If omitted, --alignment-dir is scanned by tape.")
    parser.add_argument("--alignment-dir", default=None,
                        help="Directory holding compare_*/alignment.json from "
                             "dual_compare.sh (default: common root's "
                             "runs)")
    parser.add_argument("--dvd-side", choices=["auto", "left", "right"],
                        default="auto",
                        help="Which alignment side is the DVD .mpg "
                             "(default: auto-detect by .mpg extension)")
    parser.add_argument("--duration", type=float, default=10.0,
                        help="Centred window length per spot (default: 10)")
    parser.add_argument("--speed", default="0.5",
                        help="Playback speed, e.g. 0.5 or 0.25 (default: 0.5)")
    parser.add_argument("--no-slow", action="store_true",
                        help="Play at normal speed instead of --speed")
    parser.add_argument("--tape", default=None,
                        help="Only spots whose tape key matches")
    parser.add_argument("--type", default=None, dest="evtype",
                        help="Only spots whose nearest event type matches")
    parser.add_argument("--filter", default=None,
                        help="Only rows containing this text")
    parser.add_argument("--list", action="store_true",
                        help="Print resolved spots and exit (no playback)")
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()

    tsv_path = pathlib.Path(args.tsv)
    if not tsv_path.exists():
        print(f"ERROR: TSV not found: {tsv_path}", file=sys.stderr)
        return 1

    view_sh = (pathlib.Path(args.view_dropout) if args.view_dropout
               else pathlib.Path(__file__).resolve().parent / "view_dropout.sh")
    if not view_sh.exists():
        print(f"ERROR: view_dropout.sh not found at {view_sh} "
              f"(use --view-dropout)", file=sys.stderr)
        return 1

    forced_dv = pathlib.Path(args.dv) if args.dv else None
    dv_dir = pathlib.Path(args.dv_dir) if args.dv_dir else None

    # Read and filter rows.
    rows = []
    with open(tsv_path, newline="") as f:
        for row in csv.DictReader(f, delimiter="\t"):
            src = row.get("source_file", "")
            if not src or not row.get("position"):
                continue
            key = tape_key(pathlib.Path(src).name)
            if args.tape and tape_key_str(key) != args.tape:
                continue
            if args.evtype and row.get("event_type", "") != args.evtype:
                continue
            if args.filter:
                hay = " ".join([row.get("label", ""), src,
                                row.get("note", "")])
                if args.filter.lower() not in hay.lower():
                    continue
            rows.append((key, row))

    if not rows:
        print("No bookmarks matched the filters.")
        return 0

    # Load alignments only when needed (dvd target).
    alignments = {}
    if args.target == "dvd":
        alignments = load_alignments(args.alignment, args.alignment_dir)
        if not alignments:
            root = pathlib.Path(os.environ.get(
                "VIDEO_PRESERVATION_ROOT",
                pathlib.Path.home() / "VideoPreservation"))
            where = args.alignment or (args.alignment_dir or
                                       str(root / "work" / "comparisons"))
            print(f"ERROR: no alignment.json found ({where}). Run "
                  f"dual_compare.sh on each DV/DVD pair first.", file=sys.stderr)
            return 1

    # Resolve each row to a (target file, position) and dedup.
    # A spot is (key, target_path, row, position_str, label_suffix).
    dv_maps = {}   # cache per dv_dir
    spots = []
    seen = set()
    missing = set()
    for key, row in rows:
        src = pathlib.Path(row["source_file"])
        position = row["position"]
        suffix = ""
        if args.target == "enhanced":
            target = src
        elif args.target == "dvd":
            align = alignments.get(key)
            if align is None:
                missing.add(tape_key_str(key) + " (no alignment.json)")
                continue
            target, sign = resolve_dvd(align, args.dvd_side)
            dv_secs = float(row.get("position_seconds") or 0)
            mpg_secs = dv_secs + sign * offset_at(align, dv_secs)
            position = fmt_tc(mpg_secs)
            suffix = " DVD2008"
        elif forced_dv is not None:
            target = forced_dv
        elif src.suffix.lower() == ".dv":
            target = src          # bookmark was taken on the DV itself
        else:
            base = dv_dir or src.parent.parent   # .../enhanced/ -> capture root
            if base not in dv_maps:
                dv_maps[base] = build_dv_map(base)
            target = dv_maps[base].get(key)
            if target is None:
                missing.add(tape_key_str(key) + " (no .dv)")
                continue
        dedup_key = (str(target), position)
        if dedup_key in seen:
            continue
        seen.add(dedup_key)
        spots.append((key, target, row, position, suffix))

    for k in sorted(missing):
        print(f"WARNING: skipped tape {k}", file=sys.stderr)

    if not spots:
        print("No spots to examine after resolving target files.")
        return 1

    # Order by tape then DV position (original detection order).
    spots.sort(key=lambda x: (x[0], float(x[2].get("position_seconds") or 0)))

    target_desc = {"dv": "DV source", "enhanced": "derived",
                   "dvd": "2008 DVD .mpg"}[args.target]
    print(f"{len(spots)} spot(s) to examine ({target_desc}):\n")
    for i, (key, target, row, position, suffix) in enumerate(spots, 1):
        etype = row.get("event_type", "-") or "-"
        note = row.get("note", "") or ""
        shifted = ("" if position == row["position"]
                   else f"  (DV {row['position']})")
        print(f"  {i:2d}. {tape_key_str(key):20s} {position:>13}{shifted}"
              f"  {etype:11s} {note}")
    if args.list:
        return 0

    print("\nFor each clip: it opens paused and centred on the defect. Play, "
          "then use . / , to step onto the bad frame; press b to (re)bookmark; "
          "q to advance to the next.\n")

    half = args.duration / 2.0
    for i, (key, target, row, position, suffix) in enumerate(spots, 1):
        etype = row.get("event_type", "-") or "-"
        label = tape_key_str(key) + suffix
        cmd = [str(view_sh), "--label", label]
        if not args.no_slow:
            cmd += ["--speed", str(args.speed)]
        cmd += [str(target), position, f"{args.duration:.0f}"]
        # Mark the defect at clip centre in the title when we know the type.
        if etype not in ("", "-"):
            cmd.append(f"+{half:.1f}s:{etype}")

        print(f"=== [{i}/{len(spots)}] {label}  {position}  "
              f"{etype}{('  -- ' + row['note']) if row.get('note') else ''} ===")
        if not target.exists():
            print(f"    SKIP: file not found: {target}", file=sys.stderr)
            continue
        try:
            completed = subprocess.run(cmd, check=False)
            if completed.returncode != 0:
                print(
                    f"[ERROR] Viewer exited with status {completed.returncode}: {target}",
                    file=sys.stderr,
                )
                return 1
        except KeyboardInterrupt:
            print("\nInterrupted.")
            break

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
