#!/usr/bin/env python3
"""Correct chapter mark times in an annotation set, frame-exactly.

Three repairs, matching the three shapes check_chapter_alignment.py reports:

  --shift N     every mark moves by N frames. For a set written before the
                media was trimmed: dv_trim.sh records the trim but does not
                touch chapters, so the marks are left late by exactly the
                number of frames removed from the head.
  --snap        every mark moves to the scene cut nearest to it. For a set
                whose error accumulates down the tape, where no single shift
                can fit. Marks with no detectable cut are left alone.
  --set N=TIME  one mark moves to one time. For an isolated slip, and for the
                first mark, which usually has no cut to snap to.

Nothing is written without --apply; the default is a plan. Both chapters.txt
and chapters_raw.tsv are rewritten together, because a set where they disagree
is worse than one that is merely wrong.

Frame-exactness is preserved and required. Times are converted to whole frames
on the media's own grid -- its first picture's timestamp plus n/fps, which on
DV starts at zero and on a DVD program stream a fraction of a frame later --
checked to be already frame-exact before any arithmetic, and converted back. A
retime that introduced sub-frame values would undo what
snap_chapters_to_frame.py exists to repair.
"""
from __future__ import annotations

import argparse
import datetime
import os
import shutil
import tempfile
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "libexec"))
import cut_scan  # noqa: E402

__version__ = "1.0.0"

REQUIRED_TOOLS = ("ffmpeg", "ffprobe")


def hms(seconds):
    """HH:MM:SS.mmm, signed. A rejected plan has to stay readable, so a
    negative time is shown as such rather than wrapping into nonsense."""
    sign = "-" if seconds < 0 else ""
    seconds = abs(seconds)
    return "%s%02d:%02d:%06.3f" % (sign, seconds // 3600, seconds // 60 % 60, seconds % 60)


def parse_set(items, chapter_count):
    """{chapter number: seconds} from the --set arguments, validated.

    One parse, one set of accepted forms. The result decides both which rows
    are exempt from the frame-exactness guard and which rows are rewritten, so
    the two can never disagree about what "chapter 6" means.
    """
    wanted = {}
    for item in items or []:
        if "=" not in item:
            sys.exit(f"[ERROR] --set needs N=TIME, got {item!r}")
        key, value = item.split("=", 1)
        try:
            number = int(key)
        except ValueError:
            sys.exit(f"[ERROR] --set chapter number is not a number: {key!r}")
        if not 1 <= number <= chapter_count:
            sys.exit(f"[ERROR] --set chapter {number} is out of range "
                     f"(1-{chapter_count})")
        if number in wanted:
            sys.exit(f"[ERROR] --set gives chapter {number} more than once")
        wanted[number] = parse_time(value)
    return wanted


def parse_time(text):
    """Seconds from HH:MM:SS.mmm, MM:SS, or a bare number."""
    parts = text.split(":")
    try:
        if len(parts) == 1:
            return float(parts[0])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
    except ValueError:
        pass
    raise argparse.ArgumentTypeError(f"not a time: {text!r}")


def read_raw(path):
    with open(path, encoding="utf-8") as handle:
        header = next(handle, "").rstrip("\n")
        if not header.startswith("dv_secs"):
            sys.exit(f"[ERROR] not a chapters_raw.tsv (no dv_secs header): {path}")
        rows = []
        for line in handle:
            if not line.strip():
                continue
            secs, tc, title = line.rstrip("\n").split("\t")
            # The original strings are kept so an untouched row can be written
            # back byte-for-byte. Reformatting every row would make an ordinary
            # diff show the whole file for a one-mark edit, hiding the actual
            # change among cosmetic ones.
            rows.append([float(secs), title, secs, tc])
    if not rows:
        sys.exit(f"[ERROR] no chapters in {path}")
    return header, rows


def render_raw(header, rows):
    """The TSV text. Untouched rows reproduce their original string exactly, so
    an ordinary diff shows the edit rather than the whole file reformatted."""
    out = [header]
    for row in rows:
        secs, title = row[0], row[1]
        original = row[2] if len(row) > 2 else None
        original_tc = row[3] if len(row) > 3 else None
        if original is not None and abs(float(original) - secs) < 1e-9:
            out.append("%s\t%s\t%s" % (original, original_tc, title))
        else:
            out.append("%.6f\t%s\t%s" % (secs, hms(secs), title))
    return "\n".join(out) + "\n"


def render_txt(rows):
    """The OGM text. Always regenerated in full: it is derived, not authored."""
    out = []
    for number, row in enumerate(rows, 1):
        out.append("CHAPTER%02d=%s" % (number, hms(row[0])))
        out.append("CHAPTER%02dNAME=%s" % (number, row[1]))
    return "\n".join(out) + "\n"


def publish(path, text):
    """Stage beside the target and replace, carrying the existing mode across.

    mktemp-style files are created 0600, so publishing one without setting its
    mode would silently make a readable annotation private.
    """
    directory = os.path.dirname(os.path.abspath(path))
    mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o644
    handle = tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=directory,
                                         prefix=".retime_", suffix=".tmp", delete=False)
    try:
        handle.write(text)
        handle.close()
        os.chmod(handle.name, mode)
        os.replace(handle.name, path)
    except BaseException:
        handle.close()
        if os.path.exists(handle.name):
            os.unlink(handle.name)
        raise


def write_set(raw_path, txt_path, header, rows):
    """Write the pair, or neither.

    Both texts are rendered before either destination is touched, so a failure
    while producing one cannot leave a rewritten TSV beside a stale chapters.txt
    -- a set whose two halves disagree is worse than one that is merely wrong.
    The final two renames are still two operations, so a crash between them
    remains conceivable; the backups taken beforehand are what covers that.
    """
    raw_text = render_raw(header, rows)
    txt_text = render_txt(rows)
    publish(raw_path, raw_text)
    publish(txt_path, txt_text)


def to_frames(secs, num, den, where, origin=0.0):
    # A mark before the first picture names the file's start, which a player
    # counts from; it has no frame number and is carried as None.
    if secs < origin - 1e-6:
        return None
    frame = round((secs - origin) * num / den)
    if abs(origin + frame * den / num - secs) > 1e-6:
        sys.exit(f"[ERROR] {where} is not on a frame boundary ({secs:.6f}s). "
                 f"Run snap_chapters_to_frame.py first; retiming a value that is "
                 f"already off-grid would carry the error forward.")
    return frame


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(__file__),
        description="Correct chapter mark times, frame-exactly.",
        epilog="Exactly one of --shift, --snap or --set is required. Nothing is "
               "written without --apply.")
    parser.add_argument("media", help="video the marks refer to")
    parser.add_argument("--chapters", metavar="FILE",
                        help="chapters_raw.tsv to correct (default: the media's "
                             "<stem>.annotations/chapters_raw.tsv)")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--shift", type=int, metavar="FRAMES",
                      help="move every mark by this many frames (negative = earlier)")
    mode.add_argument("--snap", action="store_true",
                      help="move every mark to its nearest scene cut")
    mode.add_argument("--set", action="append", default=[], metavar="N=TIME",
                      help="move chapter N to TIME (repeatable); TIME is "
                           "HH:MM:SS.mmm, MM:SS, or seconds")
    parser.add_argument("--max-snap", type=float, default=1.0, metavar="SECONDS",
                        help="with --snap, ignore a cut further than this from the "
                             "mark, so a mark is never dragged onto an unrelated "
                             "scene (default: 1.0)")
    parser.add_argument("--threshold", type=float, default=cut_scan.DEFAULT_THRESHOLD,
                        metavar="SCORE", help="scene-change sensitivity for --snap")
    parser.add_argument("--reason", default="retime", metavar="LABEL",
                        help="word used in the backup filenames (default: retime)")
    parser.add_argument("--apply", action="store_true",
                        help="write the changes; without it, only the plan is printed")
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

    stem, _ = os.path.splitext(args.media)
    raw_path = args.chapters or os.path.join(stem + ".annotations", "chapters_raw.tsv")
    txt_path = os.path.join(os.path.dirname(raw_path), "chapters.txt")
    if not os.path.isfile(raw_path):
        sys.exit(f"[ERROR] no chapters_raw.tsv at {raw_path}")

    num, den = cut_scan.frame_rate(args.media)
    fps = num / den
    # The grid the marks must sit on: the first picture's timestamp, then one
    # frame at a time. Zero on DV; the audio lead-in on a DVD program stream.
    origin = cut_scan.frame_origin(args.media)
    media_frames = round((cut_scan.duration(args.media) - origin) * fps)

    def secs_of(frame):
        return 0.0 if frame is None else origin + frame * den / num

    header, rows = read_raw(raw_path)
    # Rows about to be replaced outright by --set are exempt from the
    # frame-exactness guard: it exists so arithmetic is never carried forward
    # on an off-grid value, and a row whose value is discarded carries nothing
    # forward. Refusing them would force a separate snap first, which would
    # itself have to guess the very boundary --set is being used to state.
    # Parsed once, before the frame guard, and used both to exempt the rows
    # being replaced and to apply them. Parsing twice invited the two to
    # disagree: an accepted form such as "+6" satisfied int() in the applying
    # pass but not isdigit() in the exempting one, so the guard refused the
    # very row that was about to be overwritten.
    wanted = parse_set(args.set, len(rows))
    frames = [(None if row[0] < origin - 1e-6 else round((row[0] - origin) * num / den))
              if i in wanted else to_frames(row[0], num, den, f"chapter {i}", origin)
              for i, row in enumerate(rows, 1)]
    new = list(frames)
    notes = ["" for _ in rows]

    if args.shift is not None:
        # The start is not a frame and does not move: what precedes the first
        # picture is still the start after any shift.
        new = [None if f is None else f + args.shift for f in frames]
        notes = ["at start, left alone" if f is None else f"{args.shift:+d}" for f in frames]
    elif args.snap:
        for i, row in enumerate(rows):
            secs = row[0]
            if frames[i] is None or secs <= origin + 1.0 / fps:
                notes[i] = "at start, left alone"
                continue
            cut = cut_scan.nearest_cut(args.media, secs, span=args.max_snap,
                                       threshold=args.threshold, fps=fps)
            if cut is None:
                notes[i] = "no cut, left alone"
                continue
            new[i] = round((cut - origin) * fps)
            notes[i] = f"{new[i] - frames[i]:+d}"
    else:
        for number, secs in wanted.items():
            new[number - 1] = None if secs < origin - 1e-6 else round((secs - origin) * fps)
            was, now = frames[number - 1], new[number - 1]
            notes[number - 1] = ("set" if was is None or now is None else f"{now - was:+d}")

    problems = []
    if new[0] is not None and new[0] < 0:
        problems.append(f"chapter 1 would move to frame {new[0]}, before the start")
    for i, frame in enumerate(new, 1):
        if frame is not None and frame >= media_frames:
            problems.append(f"chapter {i} would land at or past the end of the media")
    for i, (a, b) in enumerate(zip(new, new[1:]), 2):
        if secs_of(b) <= secs_of(a):
            problems.append(f"chapter {i} would not advance past chapter {i - 1}")

    print(f"{args.media}   {len(rows)} chapters at {fps:.6f} fps"
          + (f", frames from {origin:.6f}s" if origin else ""))
    print(f"{'ch':>4} {'from':>13} {'to':>13} {'move':>7}  title")
    for i, (frame, target) in enumerate(zip(frames, new), 1):
        changed = "" if frame == target else " *"
        print(f"{i:>4} {hms(secs_of(frame)):>13} {hms(secs_of(target)):>13} "
              f"{notes[i - 1]:>7}{changed}  {rows[i - 1][1][:40]}")
    moved = sum(1 for a, b in zip(frames, new) if a != b)
    print(f"\n{moved} of {len(rows)} marks would move")

    if problems:
        for problem in problems:
            print(f"[ERROR] {problem}", file=sys.stderr)
        return 1
    if not args.apply:
        print("Plan only. Re-run with --apply to write it.")
        return 0

    stamp = datetime.datetime.now().strftime("%Y%m%d")
    for path in (raw_path, txt_path):
        if os.path.isfile(path):
            backup = f"{path}.pre_{args.reason}_{stamp}.bak"
            if os.path.exists(backup):
                sys.exit(f"[ERROR] backup already exists: {backup}\n"
                         f"        use a different --reason rather than overwriting it")
            shutil.copy2(path, backup)
            print(f"[INFO] backed up {os.path.basename(path)} -> {os.path.basename(backup)}")

    write_set(raw_path, txt_path, header,
              [[secs_of(frame), row[1], row[2], row[3]]
               for frame, row in zip(new, rows)])
    print(f"[INFO] wrote {raw_path} and {txt_path}")
    print("[INFO] the media itself is unchanged; apply chapters with chapters.sh apply")
    return 0


if __name__ == "__main__":
    sys.exit(main())
