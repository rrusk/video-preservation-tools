#!/usr/bin/env python3
"""snap_chapters_to_frame.py — restore frame-exact precision to chapters_raw.tsv

Older revisions of the chapter viewer rewrote every row of chapters_raw.tsv
through float() -> "%.3f", truncating dv_secs to millisecond precision on every
edit. That is fixed going forward; this tool repairs files already edited under
the old code.

Each stored dv_secs is snapped to the nearest exact frame boundary on the
media's grid (1001/30000 s for NTSC 29.97 drop-frame, from the first picture's
timestamp), which removes the residual truncation error. Rows whose delta is
larger than millisecond truncation can explain are flagged for manual review
rather than silently corrected.

The grid starts where the media's first picture is. On DV that is zero. On a
DVD program stream it is the audio lead-in, a fraction of a frame, so when the
set sits in <stem>.annotations/ beside its <stem>.mpg the origin is read from
the file (a one-frame decode); with no media beside it the grid is assumed to
start at zero, as for DV.

See chapters/README.md for why this is recoverable, the mpv seek-arithmetic bug
it also closes, and what it cannot determine.

Usage
-----
    # Dry run (default) -- report only, no files touched:
    snap_chapters_to_frame.py path/to/chapters_raw.tsv [more paths...]

    # Recursively find every chapters_raw.tsv under a directory tree:
    snap_chapters_to_frame.py --root /path/to/media

    # Actually write corrected files (originals backed up first):
    snap_chapters_to_frame.py --apply path/to/chapters_raw.tsv

Safety
------
--apply writes a timestamped backup (chapters_raw.tsv.bak-YYYYMMDD-HHMMSS)
before touching anything, and rewrites only rows that actually change. Flagged
rows are left exactly as they are, never auto-modified.
"""
import argparse
import os
import shutil
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "libexec"))
import cut_scan  # noqa: E402

__version__ = "1.0.0"

# NTSC DV drop-frame timebase.
FPS_NUM = 30000
FPS_DEN = 1001
FRAME_SECS = FPS_DEN / FPS_NUM  # ~0.0333667 s

# A delta larger than this (ms) from the nearest frame boundary is NOT
# explainable by simple millisecond-rounding truncation (max 0.5 ms) and
# gets flagged for manual review instead of auto-corrected.
DEFAULT_FLAG_THRESHOLD_MS = 5.0


def backup_path(path: Path) -> Path:
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    return path.with_name(f"{path.name}.bak-{stamp}")


def atomic_write_text(path: Path, content: str) -> None:
    temporary = path.with_name(f".{path.name}.partial-{os.getpid()}")
    try:
        with temporary.open("x", encoding="utf-8", newline="") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.chmod(path.stat().st_mode & 0o7777)
        temporary.replace(path)
    except Exception:
        temporary.unlink(missing_ok=True)
        raise


def fmt_tc(secs: float) -> str:
    h = int(secs // 3600)
    m = int((secs % 3600) // 60)
    s = secs % 60
    return "%02d:%02d:%06.3f" % (h, m, s)


def is_half_frame(secs: float, tolerance: float = 1e-4) -> bool:
    """True when the value sits exactly between two frame boundaries.

    Marks placed against a 59.94 fps derivative land on odd 60p frames, which
    are exactly half a DV frame off the 29.97 grid. That is not truncation
    damage -- the timestamp is exact, just expressed on another timeline -- and
    it has no nearest boundary, so rounding it is a policy decision rather than
    arithmetic.
    """
    position = secs * FPS_NUM / FPS_DEN
    return abs(abs(position - int(position)) - 0.5) < tolerance


def nearest_frame_secs(secs: float, tie: str = "refuse", origin: float = 0.0) -> float:
    # A mark before the first picture names the file's start, which a player
    # counts from, and stays at zero; there is no frame there to snap to.
    if secs < origin:
        return 0.0
    position = (secs - origin) * FPS_NUM / FPS_DEN
    if tie != "refuse" and is_half_frame(secs - origin):
        # Never left to round(), whose banker's rounding would scatter ties
        # between earlier and later according to the parity of the frame
        # number. The direction is stated, not inherited.
        frame_idx = int(position) if tie == "earlier" else int(position) + 1
        return origin + frame_idx * FPS_DEN / FPS_NUM
    frame_idx = round(position)
    return origin + frame_idx * FPS_DEN / FPS_NUM


def grid_origin(tsv_path: Path) -> float:
    """Where the frame grid starts for this set: its media's first picture.

    Only a set beside its media can say; anything else is taken to start at
    zero, which is right for DV and for a set whose media is elsewhere.
    """
    annotations = tsv_path.resolve().parent
    if not annotations.name.endswith(".annotations"):
        return 0.0
    stem = annotations.name[:-len(".annotations")]
    candidates = [p for p in annotations.parent.glob(stem + ".*")
                  if p.is_file() and p.suffix.lower() in (".dv", ".mpg", ".mpeg", ".mkv", ".mp4", ".avi")]
    if len(candidates) != 1 or shutil.which("ffmpeg") is None or shutil.which("ffprobe") is None:
        return 0.0
    try:
        return cut_scan.frame_origin(str(candidates[0]))
    except cut_scan.CutScanError:
        return 0.0


def regen_chapters_txt(rows) -> str:
    """Regenerate OGM chapters.txt content from (secs, tc, title) rows,
    identical format/precision to the chapter viewer's own regen logic.

    Rows whose dv_secs will not parse are dropped here rather than crashing the
    run. The row loop above already reports them and passes them through
    untouched; sorting them by float() used to raise ValueError *after* the
    corrected .tsv had been written, so an --apply run left a repaired file on
    disk behind a traceback and a non-zero exit.
    """
    usable = []
    for row in rows:
        try:
            float(row[0])
        except (TypeError, ValueError):
            continue
        usable.append(row)
    sorted_rows = sorted(usable, key=lambda r: float(r[0]))
    out = []
    for i, (secs_str, tc, title) in enumerate(sorted_rows, 1):
        secs = float(secs_str)
        h = int(secs // 3600)
        m = int((secs % 3600) // 60)
        s = secs % 60
        out.append("CHAPTER%02d=%02d:%02d:%06.3f" % (i, h, m, s))
        out.append("CHAPTER%02dNAME=%s" % (i, title))
    return "\n".join(out) + ("\n" if out else "")


def check_chapters_txt(tsv_path: Path, out_rows, apply: bool):
    """Regenerate the sibling chapters.txt and report/apply any difference."""
    txt_path = tsv_path.with_name("chapters.txt")
    new_content = regen_chapters_txt(out_rows)

    if not txt_path.is_file():
        print("  (no chapters.txt next to this file -- nothing to verify)")
        return

    old_content = txt_path.read_text()
    if old_content == new_content:
        print("  chapters.txt: unchanged (confirms the millisecond-rounded "
              "output was never affected by this bug)")
        return

    print("  chapters.txt: DIFFERS from what regeneration produces --")
    old_lines = old_content.splitlines()
    new_lines = new_content.splitlines()
    for i, (o, n) in enumerate(zip(old_lines, new_lines)):
        if o != n:
            print(f"    line {i+1}: {o!r} -> {n!r}")
    if len(old_lines) != len(new_lines):
        print(f"    line count differs: {len(old_lines)} -> {len(new_lines)}")

    if apply:
        backup = backup_path(txt_path)
        shutil.copy2(txt_path, backup)
        atomic_write_text(txt_path, new_content)
        print(f"  -> wrote corrected chapters.txt, backup saved to {backup.name}")
    else:
        print("  -> dry run: chapters.txt would be rewritten (re-run with --apply)")


def process_file(path: Path, apply: bool, flag_threshold_ms: float,
                 tie: str = "refuse") -> tuple[int, int, int]:
    """Returns (rows_total, rows_adjusted, rows_flagged)."""
    with open(path, newline="") as f:
        lines = f.readlines()
    if not lines:
        print("  (empty file, skipping)")
        return (0, 0, 0)

    header = lines[0]
    rows = []       # [secs_str, tc, title] as read
    malformed = []  # raw lines that didn't parse, preserved as-is
    for line in lines[1:]:
        stripped = line.rstrip("\r\n")
        parts = stripped.split("\t")
        if len(parts) >= 3:
            rows.append([parts[0], parts[1], parts[2]])
        elif stripped.strip():
            malformed.append(line)

    origin = grid_origin(path)
    if origin:
        print(f"  frame grid starts at {origin:.6f}s (the media's first picture)")
    adjusted = 0
    flagged = 0
    out_rows = []
    for i, (secs_str, tc, title) in enumerate(rows, 1):
        try:
            secs = float(secs_str)
        except ValueError:
            print(f"  #{i:3d} UNPARSEABLE secs={secs_str!r} title={title!r} -- left as-is")
            out_rows.append([secs_str, tc, title])
            continue

        target = nearest_frame_secs(secs, tie, origin)
        delta_ms = (secs - target) * 1000.0

        # Below this, the "difference" is just float/string round-trip noise
        # from %.6f-second formatting (microsecond-level), not a real gap --
        # without this, already-correct rows get misreported as "adjusted".
        if abs(delta_ms) < 1e-3:
            out_rows.append([secs_str, tc, title])
            continue

        if tie != "refuse" and is_half_frame(secs - origin):
            direction = "earlier" if tie == "earlier" else "later"
            print(f"  #{i:3d} {fmt_tc(secs)} -> {fmt_tc(target)}  "
                  f"half-frame tie resolved {direction} by policy  ({title})")
            adjusted += 1
            out_rows.append([f"{target:.6f}", fmt_tc(target), title])
            continue
        if abs(delta_ms) > flag_threshold_ms:
            print(f"  #{i:3d} ⚠ REVIEW  secs={secs:.6f}  nearest_frame={target:.6f}  "
                  f"delta={delta_ms:+.3f} ms  title={title!r}")
            print(f"           delta exceeds {flag_threshold_ms} ms -- too large to be simple "
                  f"truncation; left unchanged, please verify by eye")
            flagged += 1
            out_rows.append([secs_str, tc, title])
            continue

        new_secs_str = "%.6f" % target
        new_tc = fmt_tc(target)
        print(f"  #{i:3d} snap  secs={secs:.6f} -> {target:.6f}  "
              f"delta={delta_ms:+.3f} ms  title={title!r}")
        out_rows.append([new_secs_str, new_tc, title])
        adjusted += 1

    if apply and adjusted:
        backup = backup_path(path)
        shutil.copy2(path, backup)
        content = header if header.endswith("\n") else header + "\n"
        content += "".join(f"{secs}\t{tc}\t{title}\n" for secs, tc, title in out_rows)
        content += "".join(malformed)
        atomic_write_text(path, content)
        print(f"  -> wrote corrected file, backup saved to {backup.name}")
    elif adjusted:
        print(f"  -> dry run: {adjusted} row(s) would be corrected (re-run with --apply)")

    check_chapters_txt(path, out_rows, apply)

    return (len(rows), adjusted, flagged)


def find_files(root: Path):
    yield from root.rglob("chapters_raw.tsv")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                  formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="*", type=Path,
                     help="chapters_raw.tsv file(s) to process")
    ap.add_argument("--root", type=Path,
                     help="recursively find every chapters_raw.tsv under this directory")
    ap.add_argument("--apply", action="store_true",
                     help="write corrections (default is dry-run/report only)")
    ap.add_argument("--tie", choices=("refuse", "earlier", "later"), default="refuse",
                    help="how to resolve a timestamp lying exactly between two frame "
                         "boundaries, as marks placed against a 59.94 fps derivative "
                         "do. Default refuses them, so a tie is never broken by "
                         "accident; 'earlier' keeps a chapter from starting after its "
                         "intended position")
    ap.add_argument("--flag-threshold-ms", type=float, default=DEFAULT_FLAG_THRESHOLD_MS,
                     help=f"deltas larger than this (ms) are flagged, not auto-fixed "
                          f"(default: {DEFAULT_FLAG_THRESHOLD_MS})")
    ap.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = ap.parse_args()

    files = list(args.paths)
    if args.root:
        files.extend(sorted(find_files(args.root)))
    if not files:
        ap.error("no input files -- pass path(s) or --root DIR")

    total_rows = total_adjusted = total_flagged = 0
    for path in files:
        if not path.is_file():
            print(f"=== {path}: NOT FOUND, skipping ===", file=sys.stderr)
            continue
        print(f"=== {path} ===")
        rows, adjusted, flagged = process_file(path, args.apply, args.flag_threshold_ms,
                                              args.tie)
        total_rows += rows
        total_adjusted += adjusted
        total_flagged += flagged
        print()

    print(f"Summary: {len(files)} file(s), {total_rows} chapter row(s), "
          f"{total_adjusted} snapped to frame, {total_flagged} flagged for manual review.")
    if not args.apply and total_adjusted:
        print("Dry run only -- re-run with --apply to write corrections.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
