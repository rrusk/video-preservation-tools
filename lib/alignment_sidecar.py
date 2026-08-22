#!/usr/bin/env python3
"""The alignment kept beside the media, and a comparison session's copy of it.

A pair's corrected alignment lives with the media, in the canonical
annotations folder of either file: <dir>/<stem>.annotations/alignment.json
(for a DVD transfer and its DV capture, the DVD's; build_dropout_findings.py
--copy-alignments writes it there). The tools that play the two side by side --
compare/dual_compare.sh, dv/dv_annotate.sh -- start every session from it,
so a comparison follows the alignment the archive holds rather than one
measured again, or an older one a session kept.

A session works on its own copy: S saves and blink saves go to that copy,
never to the annotations folder, which may be on a read-only archive and is
changed only by the tools that review alignment points. The copy is made
again whenever the sidecar has changed since it was taken, so points saved
in a session last only until a corrected alignment replaces them; the copy
it replaces is kept as alignment.json.prev.

The sizes an alignment records (left_file_size, right_file_size) are how a
sidecar is known to describe the files as they are: a trim or a rebuild
changes a file's size, and an alignment measured before it does not hold
after. They are the sizes of the files a blink last measured the alignment
on -- recorded when a blink is installed, and by record-sizes for an
alignment whose sizes were left behind by a rebuild that came before its
blinks.

A file made from one of them -- an enhanced or upscaled copy of the DVD
transfer or the DV capture -- has no sidecar of its own, but its source's
holds for it once moved onto its timeline: a session with no sidecar of its
own inputs is started from the sidecar of the files they were made from,
each point moved by where that input's pictures sit on its source
(lib/derivative_timeline.py measures it, once per file; the session keeps
the measurement). Two inputs made from one source -- or one input and its
source -- need no sidecar at all: where each sits on that source is their
alignment.
"""
from __future__ import annotations

import datetime
import hashlib
import json
import os
import sys

if os.path.dirname(os.path.realpath(__file__)) not in sys.path:
    sys.path.append(os.path.dirname(os.path.realpath(__file__)))
import derivative_timeline                           # noqa: E402

__version__ = "1.0.0"

USAGE = """Usage:
  alignment_sidecar.py session-folder SESSION_DIR
  alignment_sidecar.py prepare SESSION_DIR LEFT RIGHT
  alignment_sidecar.py find LEFT RIGHT
  alignment_sidecar.py seed SIDECAR SESSION_DIR [--reversed]
  alignment_sidecar.py record-sizes ALIGNMENT...

Description:
  The alignment kept beside the media, <dir>/<stem>.annotations/alignment.json
  of either file, and a comparison session's copy of it.

  session-folder
         Refuses (exit 1) a session folder that is an annotations folder
         (<stem>.annotations): a session saves into its alignment.json, and
         there that file is the sidecar itself.
  prepare
         What a player does once its session folder is chosen: refuses an
         annotations folder, as session-folder does; starts the session from
         the sidecar that describes LEFT and RIGHT (find, then seed), or,
         when either was made from another file (an enhanced copy), from the
         sidecar of their sources moved onto their timelines -- where each
         sits on its source is measured once (a few seconds a file) and kept
         in the session; and retires the session's alignment.json to
         alignment.json.prev when it records a size either file no longer
         has, so it is measured again.
  find   Prints "<sidecar path><TAB>same" or "<sidecar path><TAB>reversed"
         for the first sidecar (LEFT's folder, then RIGHT's) that describes
         these two files -- "same" when its left file is LEFT -- and nothing
         when none does. Both files must be named, by path or by name, at the
         sizes the sidecar records for them; one that records no size, or
         another (trimmed or rebuilt since), is not used, and why is said on
         stderr.
  seed   Makes SESSION_DIR/alignment.json the session's copy of SIDECAR,
         mirrored for the exchanged sides with --reversed, unless it already
         is a copy of the sidecar as it is now (SESSION_DIR/alignment_source.json
         records which, and when). A session alignment it replaces is kept as
         alignment.json.prev. Prints what it did.
  record-sizes
         Records in each ALIGNMENT the sizes its two files have now, where a
         blink saved since both files last changed vouches that it holds on
         them as they are; one with no such blink is left as it is, and the
         exit status is 1. A changed file keeps the version it replaces as
         <file>.bak-sizes-YYYYMMDD (an existing one is not overwritten).

Options:
  -h, --help     Show this help and exit.
  -V, --version  Show the version and exit."""

SOURCE = "alignment_source.json"     # in a session: which sidecar its alignment.json was copied from
CLUSTER_RADIUS = 60.0                # seconds: points this close are one node to a player's drift model
BLINKED = "fixed-target-preroll-v2"  # extraction_revision of blink points both players keep
ANNOTATE_SAVES = "resume-left-v4-fixed-target-preroll"   # how dv_annotate.sh's own saves' saved_by ends
PLACED = ("file", "size", "source", "shift", "rate", "length")   # what of a timeline shapes an alignment moved onto it


def annotations_alignment(media: str) -> str:
    """<dir>/<stem>.annotations/alignment.json for a media file."""
    folder, name = os.path.split(os.path.realpath(media))
    return os.path.join(folder, os.path.splitext(name)[0] + ".annotations", "alignment.json")


def same_file(recorded: object, recorded_size: object, actual: str) -> int | None:
    """How well a file an alignment names is `actual`, at the size the
    alignment records for it: 2 by path, 1 by name (a copy of the media
    elsewhere), 0 not named; None when it is named but no size is recorded
    or the file no longer has it -- nothing then tells it from the same
    file on an older timeline."""
    if not isinstance(recorded, str) or not recorded:
        return 0
    if os.path.realpath(recorded) == os.path.realpath(actual):
        named = 2
    elif os.path.basename(recorded) == os.path.basename(actual):
        named = 1
    else:
        return 0
    try:
        return named if int(str(recorded_size)) == os.path.getsize(actual) else None
    except (OSError, TypeError, ValueError):
        return None


def describes(data: dict, left: str, right: str) -> str | None:
    """"same" or "reversed" when an alignment record is of these two files
    at their sizes now -- in the orientation that names more of them by
    path, so inputs named alike are told apart by where they are -- "stale"
    when it names them but not at those sizes, else None."""
    best, paths, named = None, -1, False
    for order, (a, b) in (("same", (left, right)), ("reversed", (right, left))):
        first = same_file(data.get("left_file"), data.get("left_file_size"), a)
        second = same_file(data.get("right_file"), data.get("right_file_size"), b)
        if first and second:
            by_path = (first == 2) + (second == 2)
            if by_path > paths:
                best, paths = order, by_path
        elif first != 0 and second != 0:
            named = True
    return best or ("stale" if named else None)


def find(left: str, right: str) -> tuple[str, str] | None:
    """(sidecar path, "same" or "reversed") of the first annotations-folder
    alignment that describes LEFT and RIGHT."""
    seen = set()
    for media in (left, right):
        path = annotations_alignment(media)
        if path in seen or not os.path.isfile(path):
            continue
        seen.add(path)
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            print(f"  [WARN] {path} could not be read ({exc}); not used.", file=sys.stderr)
            continue
        if not isinstance(data, dict):
            continue
        order = describes(data, left, right)
        if order == "stale":
            print(f"  [WARN] {path} names these files but records no size for them, or another (trimmed "
                  f"or rebuilt since?); not used.", file=sys.stderr)
        elif order:
            return path, order
    return None


def moment(stamp: object) -> datetime.datetime | None:
    """A saved_at stamp ("2026-10-26T23:58:12.946Z") as a UTC time."""
    try:
        when = datetime.datetime.fromisoformat(str(stamp).replace("Z", "+00:00"))
    except ValueError:
        return None
    return when if when.tzinfo else when.replace(tzinfo=datetime.timezone.utc)


def last_blink(data: dict) -> datetime.datetime | None:
    """When a blink last measured this alignment: the newest saved_at of
    its blink_compare.sh points."""
    times = [moment(p.get("saved_at")) for p in data.get("offset_points") or []
             if isinstance(p, dict) and str(p.get("saved_by", "")).startswith("blink_compare.sh")]
    return max((t for t in times if t), default=None)


def sizes_since(data: dict, when: datetime.datetime | None) -> dict[str, int] | str:
    """{"left_file_size": .., "right_file_size": ..} as the two files are
    now, when neither has changed since `when` (its status-change time, which
    a trim or rebuild sets and a preserved modification time does not hide);
    otherwise why not."""
    if when is None:
        return "no blink has measured it"
    sizes = {}
    for side in ("left", "right"):
        path = data.get(f"{side}_file")
        try:
            st = os.stat(str(path))
        except (OSError, TypeError):
            return f"its {side} file {path} cannot be read"
        changed = datetime.datetime.fromtimestamp(st.st_ctime, datetime.timezone.utc)
        if changed > when:
            return (f"its {side} file changed {changed:%Y-%m-%d %H:%M} UTC, after the last blink "
                    f"({when:%Y-%m-%d %H:%M} UTC)")
        sizes[f"{side}_file_size"] = st.st_size
    return sizes


def record_sizes(path: str) -> tuple[bool, str]:
    """(vouched, what was done) for one alignment file."""
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    sizes = sizes_since(data, last_blink(data))
    if isinstance(sizes, str):
        return False, f"{path}: not changed -- {sizes}"
    if all(data.get(k) == v for k, v in sizes.items()):
        return True, f"{path}: sizes already current"
    said = ", ".join(f"{k.split('_')[0]} {data.get(k)} -> {v}" for k, v in sizes.items() if data.get(k) != v)
    backup = f"{path}.bak-sizes-{datetime.date.today():%Y%m%d}"
    if not os.path.exists(backup):
        with open(path, "rb") as src, open(backup, "wb") as dst:
            dst.write(src.read())
    data.update(sizes)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
    return True, f"{path}: {said}"


def digest(path: str) -> str:
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


def mirrored(data: dict) -> dict:
    """An alignment with its sides exchanged: offset = left - right changes
    sign and every point moves to the other file's timeline (the same
    reorientation dual_compare.sh's exchange_inputs makes)."""
    d = json.loads(json.dumps(data))
    old_offset = float(d.get("offset", 0) or 0)
    for p in d.get("offset_points") or []:
        off = float(p.get("offset", 0))
        p["secs"] = round(float(p.get("secs", 0)) - off, 6)
        p["offset"] = round(-off, 6)
    d["offset"] = round(-old_offset, 6)
    if "aligned_at_secs" in d:
        d["aligned_at_secs"] = round(float(d["aligned_at_secs"]) - old_offset, 6)
    for a, b in (("left_label", "right_label"), ("left_file", "right_file"),
                 ("left_file_size", "right_file_size")):
        if a in d or b in d:
            d[a], d[b] = d.get(b), d.get(a)
    return d


def named(d: dict, left: dict, right: dict) -> dict:
    """An alignment naming the files of two timelines, at their sizes."""
    for side, t in (("left", left), ("right", right)):
        d[f"{side}_file"], d[f"{side}_file_size"] = t["file"], t["size"]
        d[f"{side}_label"] = os.path.splitext(os.path.basename(t["file"]))[0]
    return d


def kept_by_players(points: list) -> list[list]:
    """The points each player models an alignment from, as each filters
    them (the copies of its model in its script do the same):
    dual_compare.sh keeps those with the blink revision or any saved_by,
    dv_annotate.sh those with the blink revision or saved by itself; either
    takes them all when it keeps none."""
    return [[p for p in points if p.get("extraction_revision") == BLINKED or p.get("saved_by")] or points,
            [p for p in points if p.get("extraction_revision") == BLINKED
             or str(p.get("saved_by", "")).endswith(ANNOTATE_SAVES)] or points]


def one_offset(data: dict) -> float | None:
    """The one offset both players hold an alignment at everywhere -- its
    scalar when it has no points, or what every point each keeps carries --
    or None when either models anything else."""
    points = data.get("offset_points") or []
    if not points:
        return float(data.get("offset", 0) or 0)
    held = {round(float(p.get("offset", 0)), 6) for kept in kept_by_players(points) for p in kept}
    return held.pop() if len(held) == 1 else None


def node_secs(points: list) -> list[float]:
    """Where a player's drift model puts its nodes, near enough: points
    within CLUSTER_RADIUS of the first of a run are one, at their mean."""
    runs: list[list[float]] = []
    for secs in sorted(float(p.get("secs", 0)) for p in points):
        if runs and secs - runs[-1][0] <= CLUSTER_RADIUS:
            runs[-1].append(secs)
        else:
            runs.append([secs])
    return [sum(r) / len(r) for r in runs]


def on_one_line(points: list) -> bool:
    ends = sorted(points, key=lambda p: float(p.get("secs", 0)))
    (s0, o0), (s1, o1) = [(float(p.get("secs", 0)), float(p.get("offset", 0))) for p in (ends[0], ends[-1])]
    return s1 > s0 and all(abs(float(p.get("offset", 0)) - (o0 + (o1 - o0) * (float(p.get("secs", 0)) - s0)
                                                              / (s1 - s0))) < 1e-5 for p in points)


def unfollowed(data: dict, left: dict, right: dict) -> tuple[float, float]:
    """(drift, distance): how far, at most, a player's offset strays from a
    moved alignment where it holds a node's offset flat, and how far from
    that node -- the two files' clocks drift apart there, which a flat
    offset does not follow. (0, 0) where the points a player keeps are three
    or more nodes on one line, which it follows throughout."""
    length = left.get("length") or right["length"]
    farthest = 0.0
    for kept in kept_by_players(data.get("offset_points") or []):
        at = node_secs(kept)
        if not at or (len(at) >= 3 and on_one_line(kept)):
            continue
        farthest = max([farthest, at[0], length - at[-1]] + [(b - a) / 2 for a, b in zip(at, at[1:])])
    return abs(1 - left["rate"] / right["rate"]) * farthest, farthest


def drift_notice(data: dict, left: dict, right: dict) -> list[str]:
    """The notice a session gets while a player could hold its alignment's
    offset flat for a millisecond or more of the files' drift; none
    otherwise."""
    drift, far = unfollowed(data, left, right)
    if drift < 0.001:
        return []
    return [f"  [NOTICE] The two files' clocks run {drift / far * 1e6:.1f} ppm apart, which a player does not "
            f"follow where it holds this alignment's offset flat: up to {drift * 1000:.1f} ms, {far:.0f} s from "
            f"the nearest point. A blink there adds one."]


def rebased(data: dict, left: dict, right: dict, saved_by: str = "") -> dict:
    """An alignment of two sources moved onto files made from them. `left`
    and `right` are where each file's pictures sit on its source
    (lib/derivative_timeline.py: a source time is shift + rate * the file's),
    the identity for a file that is its own source. Every point stays on the
    pictures it was measured on, so the players model the moved points as
    they modelled the source's: the same nodes, the same transitions.

    What a player cannot follow is the two files' clocks drifting apart (3
    ppm is 22 ms in two hours) where it holds a node's offset flat
    (unfollowed() says how far). An alignment both players hold at one
    offset throughout -- a scalar, or points that all carry it -- moves onto
    a line, and gets three points across the left file on it, which each
    player then follows: alongside the points it keeps, which lie on the
    same line, or in their place when it keeps none of its kind. They carry
    the blink revision when the points do; `saved_by` names where they came
    from."""
    d = json.loads(json.dumps(data))
    points = d.get("offset_points") or []
    held = one_offset(d)
    if held is not None:
        length = left.get("length") or right["length"]
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        blinked = any(p.get("extraction_revision") == BLINKED for p in points)
        for here in (0.0, length / 2, length):
            p = {"secs": left["shift"] + left["rate"] * here, "offset": held, "saved_at": stamp,
                 "saved_by": saved_by or f"alignment_sidecar.py {__version__}, its one offset on both files' clocks"}
            if blinked:
                p["extraction_revision"] = BLINKED
            points.append(p)
        points = d["offset_points"] = sorted(points, key=lambda p: float(p.get("secs", 0)))

    def moved(secs: float, offset: float) -> tuple[float, float]:
        here = (secs - left["shift"]) / left["rate"]
        there = (secs - offset - right["shift"]) / right["rate"]
        return round(here, 6), round(here - there, 6)

    for p in points:
        p["secs"], p["offset"] = moved(float(p.get("secs", 0)), float(p.get("offset", 0)))
    at, d["offset"] = moved(float(d.get("aligned_at_secs", 0) or 0), float(d.get("offset", 0) or 0))
    if "aligned_at_secs" in d:
        d["aligned_at_secs"] = at
    return named(d, left, right)


def one_source(left: dict, right: dict) -> dict:
    """The alignment of two files made from one source (or of one file and
    its source): where each sits on it -- the source against itself, moved
    onto both."""
    d = rebased({"offset": 0.0}, left, right, saved_by=f"alignment_sidecar.py {__version__}, both made from "
                                                        f"{os.path.basename(left['source'])}")
    first = d["offset_points"][0]
    d.update(offset=first["offset"], aligned_at_secs=first["secs"], aligned_by="alignment_sidecar.py")
    return d


def point_keys(path: str) -> set[tuple[float, float]]:
    try:
        with open(path, encoding="utf-8") as fh:
            return {(round(float(p["secs"]), 3), round(float(p["offset"]), 6))
                    for p in json.load(fh).get("offset_points") or []}
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return set()


def refused_session(session: str) -> str:
    """Why a folder may not hold a comparison session, or "": an annotations
    folder holds the media's own records, its alignment.json the sidecar
    itself, which a session's saves would then overwrite."""
    if os.path.basename(os.path.realpath(session)).endswith(".annotations"):
        return (f"{session} is an annotations folder kept beside the media; a session saves into its "
                f"alignment.json, so it needs a folder of its own -- run without --resume, or name another")
    return ""


def stale_session(alignment: str, left: str, right: str) -> str:
    """Why a session's alignment no longer describes LEFT and RIGHT: a size
    it records that the file no longer has; "" when it records none other."""
    try:
        with open(alignment, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return ""
    for side, media in (("left", left), ("right", right)):
        recorded = data.get(f"{side}_file_size") if isinstance(data, dict) else None
        if recorded in (None, ""):
            continue
        try:
            now = os.path.getsize(media)
            if int(str(recorded)) != now:
                return f"it records the {side} file at {recorded} bytes, which is {now} bytes now"
        except (OSError, ValueError):
            return f"its {side} file size {recorded!r} cannot be checked"
    return ""


def prepare(session: str, left: str, right: str) -> list[str]:
    """A player's session, made ready for its inputs: started from their
    sidecar, or its own alignment retired when the files have changed since
    it was saved. The lines to print."""
    why = refused_session(session)
    if why:
        raise ValueError(why)
    found = find(left, right)
    out = seed(found[0], session, found[1] == "reversed") if found else derive(session, left, right)
    alignment = os.path.join(session, "alignment.json")
    why = stale_session(alignment, left, right) if os.path.isfile(alignment) else ""
    if why:
        os.replace(alignment, alignment + ".prev")
        out.append(f"  [NOTICE] The session's alignment no longer describes these files ({why}); kept as "
                   f"alignment.json.prev, and the alignment is measured again.")
    return out


def copied_from(session: str) -> dict:
    """What the session's alignment.json was copied from, as recorded."""
    try:
        with open(os.path.join(session, SOURCE), encoding="utf-8") as fh:
            source = json.load(fh)
    except (OSError, ValueError):
        return {}
    return source if isinstance(source, dict) else {}


def is_copy(session: str, want: dict) -> bool:
    return os.path.isfile(os.path.join(session, "alignment.json")) \
        and all(copied_from(session).get(k) == v for k, v in want.items())


def record(session: str, **fields) -> None:
    """Set fields of the session's alignment_source.json."""
    path = os.path.join(session, SOURCE)
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        json.dump({**copied_from(session), **fields}, fh, indent=2)
        fh.write("\n")
    os.replace(path + ".tmp", path)


def install(session: str, data: dict, want: dict) -> list[str]:
    """Make the session's alignment.json `data`, copied from `want`; an
    alignment it replaces is kept as alignment.json.prev. The lines to
    print about that."""
    alignment = os.path.join(session, "alignment.json")
    source_path = os.path.join(session, SOURCE)
    try:
        with open(alignment, encoding="utf-8") as fh:
            held = json.load(fh)
    except (OSError, ValueError):
        held = None
    out = []
    tmp = alignment + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    if held is not None and held != data:
        extra = len(point_keys(alignment) - point_keys(tmp))
        os.replace(alignment, alignment + ".prev")
        out.append("  Previous session alignment kept as alignment.json.prev"
                   + (f" ({extra} point(s) the sidecar does not have)" if extra else ""))
    os.replace(tmp, alignment)
    with open(source_path + ".tmp", "w", encoding="utf-8") as fh:
        json.dump({**want, "copied_at": datetime.datetime.now(datetime.timezone.utc)
                   .strftime("%Y-%m-%dT%H:%M:%SZ"), "copied_by": f"alignment_sidecar.py {__version__}"},
                  fh, indent=2)
        fh.write("\n")
    os.replace(source_path + ".tmp", source_path)
    return out


def seed(sidecar: str, session: str, reversed_: bool = False) -> list[str]:
    """Make the session's alignment.json its copy of the sidecar; the lines
    to print."""
    why = refused_session(session)
    if why:
        raise ValueError(why)
    want = {"sidecar": os.path.realpath(sidecar), "sha256": digest(sidecar), "mirrored": reversed_,
            "moved": None}
    if is_copy(session, want):
        return [f"  Alignment: this session's copy of {sidecar}"]
    with open(sidecar, encoding="utf-8") as fh:
        data = json.load(fh)
    if reversed_:
        data = mirrored(data)
        data["note"] = (str(data.get("note", "")) + " [copied with left/right exchanged]").strip()
    n = len(data.get("offset_points") or [])
    return ([f"  Alignment: copied from {sidecar} ({n} point(s)" + (", left/right exchanged" if reversed_ else "")
             + ")"] + install(session, data, want)
            + ["             Saves in this session go to its copy; the sidecar is not changed."])


def derive(session: str, left: str, right: str) -> list[str]:
    """Start a session from what its inputs were made from, when either was
    made from another file: the sidecar of their sources moved onto their
    timelines, or, both made from one source, where each sits on it. Where a
    file sits on its source is measured once and kept in the session's
    alignment_source.json and the shared derivative cache while neither file
    changes. The lines to print;
    none when neither input was made from another file."""
    sources = [derivative_timeline.source_of(p) or p for p in (left, right)]
    if sources == [left, right]:
        return []
    names = [os.path.basename(p) for p in sources]
    found = None
    if os.path.realpath(sources[0]) != os.path.realpath(sources[1]):
        found = find(*sources)
        if not found:
            return [f"  [NOTICE] These were made from {names[0]} and {names[1]}, and no sidecar describes those "
                    f"two; nothing is copied into the session."]
    kept = copied_from(session).get("timelines")
    kept = list(kept.values()) if isinstance(kept, dict) else []      # either side: inputs may be exchanged
    timelines = []
    for path, source in zip((left, right), sources):
        held = [t for t in kept if derivative_timeline.current(t, path, source)]
        if path == source:
            timelines.append(derivative_timeline.identity(path))
        elif held:
            timelines.append(held[0])
        else:
            try:
                timelines.append(derivative_timeline.cached_measure(source, path))
            except (OSError, ValueError) as exc:
                return [f"  [NOTICE] {exc}; nothing is copied into the session."]
    measured = {"left": timelines[0], "right": timelines[1]}
    want = {"sidecar": os.path.realpath(found[0]) if found else None,
            "sha256": digest(found[0]) if found else None,
            "mirrored": bool(found) and found[1] == "reversed",
            "moved": [{k: t[k] for k in PLACED if k in t} for t in timelines]}
    if is_copy(session, want):
        # Measured again (a file touched, not changed) to the same place: the copy, and its saves, stand.
        if copied_from(session).get("timelines") != measured:
            record(session, timelines=measured)
        try:
            with open(os.path.join(session, "alignment.json"), encoding="utf-8") as fh:
                held = json.load(fh)
        except (OSError, ValueError):
            held = {}
        return ([f"  Alignment: this session's copy, derived from {found[0] if found else sources[0]}"]
                + (drift_notice(held, *timelines) if isinstance(held, dict) else []))     # its saves since count
    if found:
        with open(found[0], encoding="utf-8") as fh:
            data = json.load(fh)
        if want["mirrored"]:
            data = mirrored(data)
        data = rebased(data, *timelines)
        data["note"] = (str(data.get("note", "")) + " [moved onto files made from its own"
                        + (", left/right exchanged" if want["mirrored"] else "") + "]").strip()
        head = (f"  Alignment: derived from {found[0]} ({len(data.get('offset_points') or [])} point(s)"
                + (", left/right exchanged" if want["mirrored"] else "") + ")")
        saves = "Saves in this session go to its copy; the sidecar is not changed."
    else:
        data = one_source(*timelines)
        head = f"  Alignment: derived from where each sits on {names[0]}, which both show"
        saves = "Saves in this session go to its alignment.json."
    return ([head] + [f"             {side}: {derivative_timeline.describe(t)}"
                      for side, t in zip(("left", "right"), timelines) if t["file"] != t["source"]]
            + install(session, data, {**want, "timelines": measured}) + [f"             {saves}"]
            + drift_notice(data, *timelines))


def main(argv: list[str]) -> int:
    if argv[:1] in (["-h"], ["--help"]):
        print(USAGE)
        return 0
    if argv[:1] in (["-V"], ["--version"]):
        print(f"alignment_sidecar.py {__version__}")
        return 0
    try:
        if len(argv) == 2 and argv[0] == "session-folder":
            why = refused_session(argv[1])
            if why:
                raise ValueError(why)
            return 0
        if len(argv) == 4 and argv[0] == "prepare":
            for line in prepare(argv[1], argv[2], argv[3]):
                print(line)
            return 0
        if len(argv) in (3, 4) and argv[0] == "seed" and argv[3:] in ([], ["--reversed"]):
            for line in seed(argv[1], argv[2], reversed_=argv[3:] == ["--reversed"]):
                print(line)
            return 0
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1
    if len(argv) == 3 and argv[0] == "find":
        found = find(argv[1], argv[2])
        if found:
            print(f"{found[0]}\t{found[1]}")
        return 0
    if len(argv) >= 2 and argv[0] == "record-sizes" and not any(a.startswith("-") for a in argv[1:]):
        status = 0
        for path in argv[1:]:
            try:
                vouched, said = record_sizes(path)
            except (OSError, ValueError) as exc:
                vouched, said = False, f"{path}: not changed -- {exc}"
            print(said)
            status |= not vouched
        return status
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
