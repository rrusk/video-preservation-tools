import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import urllib.request
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("compare_capture_units", HERE / "compare_capture_units.py")
C = importlib.util.module_from_spec(spec)
spec.loader.exec_module(C)


def ev(side, frame, kind="line", rows=(50, 51), frames=1):
    return {"side": side, "frame": frame, "frame_own": frame, "frames": frames, "type": kind,
            "rows": rows, "field": "even"}


# Events of both captures within SAME_MOMENT frames are one moment, flagged by
# whichever captures found it; a dense run is cut into moments of at most
# MOMENT_SPAN frames so none is too long to judge.
def test_moments_group_events_close_in_time_and_say_who_flagged_them():
    ms = C.group_moments([ev("a", 100), ev("b", 101), ev("a", 400), ev("b", 533, "band", None, 2)]
                         + [ev("a", 1000 + 2 * k) for k in range(12)])
    assert [(m["first"], m["last"], m["flagged"]) for m in ms[:3]] == [(100, 101, "both"), (400, 400, "a"), (533, 534, "b")]
    dense = ms[3:]
    assert len(dense) == 2 and dense[0]["first"] == 1000 and dense[1]["first"] - dense[0]["first"] > C.MOMENT_SPAN
    assert C.overscan({"events": [ev("a", 1, rows=(0, 1))]}) and not C.overscan({"events": [ev("a", 1, rows=(0, 41))]})
    assert not C.overscan({"events": [ev("a", 1, "corrupt", None)]})


# The side-by-side shows one moment in both captures: the frame most of the
# moment's events flag, B at A's frame plus the offset -- not each capture at
# its own event, which may be a frame or two apart.
def test_the_side_by_side_shows_one_moment_in_both_captures():
    events = [{"side": "a", "frame_own": 54618}, {"side": "a", "frame_own": 54620}, {"side": "b", "frame_own": 54618}]
    assert C.pair_frames(events, -2) == (54620, 54618)
    assert C.pair_frames([{"side": "b", "frame_own": 420}], -33) == (453, 420)
    assert C.pair_frames([{"side": "a", "frame_own": 7}, {"side": "a", "frame_own": 5}], 3) == (5, 8)


# A tape names its folder under stills/, which a build empties of what it does
# not want: a tape that is not a plain name -- "..", a path, a folder linked
# elsewhere -- stops the build before anything is deleted.
def test_a_tape_that_is_not_a_plain_name_stops_the_build(tmp_path):
    d = tmp_path / "cmp"
    d.mkdir()
    for bad in ("..", ".", "/tmp/x", "a/b", ""):
        (d / "pairs.tsv").write_text(f"tape\tlabel_a\tdv_a\tlabel_b\tdv_b\n{bad}\tA\ta.dv\tB\tb.dv\n")
        with pytest.raises(SystemExit, match="not a plain name"):
            C.build(str(d), log=lambda *a: None)
        assert (d / "pairs.tsv").exists()
    (d / "stills").mkdir()
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    (elsewhere / "keep.txt").write_text("not the build's")
    (d / "stills" / "linked").symlink_to(elsewhere)
    with pytest.raises(SystemExit, match="would not be in"):
        C.stills_dir(str(d), "linked")
    assert (elsewhere / "keep.txt").exists()
    assert C.stills_dir(str(d), "t1") == str((d / "stills" / "t1").resolve())


# Events are grouped by their exact placement, not the anchors': a B event
# the anchors put three frames from A's (offsets -30 and -33 either side of
# frames B lost) is the same moment once its moment is placed exactly, and the
# moment's bounds come from the placed frames.
def test_moments_are_grouped_by_their_exact_placement():
    a = {"side": "a", "frame": 1000, "frame_own": 1000, "frames": 1, "type": "line", "rows": (50, 51), "field": ""}
    b = {"side": "b", "frame": 997, "frame_own": 967, "frames": 1, "type": "line", "rows": (50, 51), "field": ""}
    lone = {"side": "b", "frame": 530, "frame_own": 500, "frames": 2, "type": "band", "rows": (200, 230), "field": ""}
    calls = []

    def place(ms):
        calls.append(len(ms))
        return [(-33, True)] * len(ms)
    ms = C.settle_moments([a, b, lone], place, log=lambda *x: None)
    assert [(m["first"], m["last"], m["flagged"], m["offset"]) for m in ms] == [(533, 534, "b", -33), (1000, 1000, "both", -33)]
    assert calls == [3, 2]                                     # placed, regrouped, placed again: settled


# A placement that keeps moving an event in and out of its neighbour's moment
# stops after a few rounds, says so, and keeps the last grouping -- each
# moment's bounds from its own events' placed frames.
def test_a_grouping_that_never_settles_is_kept_with_a_warning():
    a = {"side": "a", "frame": 100, "frame_own": 100, "frames": 1, "type": "line", "rows": (50, 51), "field": ""}
    b = {"side": "b", "frame": 105, "frame_own": 100, "frames": 1, "type": "line", "rows": (50, 51), "field": ""}
    flips = []

    def place(ms):
        flips.append(len(ms))
        return [(0 if len(flips) % 2 else 5, True)] * len(ms)      # in, out, in, out ...
    said = []
    ms = C.settle_moments([a, b], place, log=said.append)
    assert any("[WARN]" in x for x in said) and len(flips) == 5
    for m in ms:
        frames = [e["frame"] for e in m["events"]]
        assert m["first"] == min(frames) and m["last"] == max(frames) and "offset" in m and "placed" in m


# A verdict stays with the moment it was given on: through a rebuild, on the
# one moment whose detector events are exactly those -- frame, kind, rows,
# length and field -- whatever it is now named. A moment split, merged or
# changed under the same name, or a verdict whose events cannot be known,
# detaches the verdict into reviews_detached.tsv with why, never onto another
# moment. Of two verdicts for one moment the later stays.
def mev(side, f, rows=(50, 51), frames=1, field="even"):
    return {"side": side, "frame_own": f, "type": "line", "rows": rows, "frames": frames, "field": field}


def mitem(key, *events):
    return {"key": key, "tape": "t1", "events": list(events)}


def mrv(key, verdict, at, events=""):
    return {"key": key, "tape": "t1", "verdict": verdict, "note": "", "reviewed_at": at, "events": events}


def detached_why(d):
    import csv as _csv
    with open(d / C.REVIEWS_DETACHED) as fh:
        return {r["key"]: r["why"] for r in _csv.DictReader(fh, delimiter="\t")}


def test_a_verdict_follows_only_the_exact_moment_it_was_given_on(tmp_path):
    full = "a:600:line:50-51:1:even"
    old = [mitem("t1@97", mev("b", 67)),                       # renamed: same event, new first frame
           mitem("t1@150", mev("a", 150), mev("b", 120)),       # split into an A moment and a B moment
           mitem("t1@200", mev("a", 200)),                     # the name stays, a B event joins it
           mitem("t1@300", mev("a", 300)), mitem("t1@302", mev("b", 272)),   # merged into one
           mitem("t1@500", mev("a", 500)),                     # unchanged
           mitem("t1@600", mev("a", 600)),
           mitem("t1@700", mev("a", 700))]                     # the same event, now ten frames on the other field
    new = [mitem("t1@100", mev("b", 67)), mitem("t1@150", mev("a", 150)), mitem("t1@152", mev("b", 120)),
           mitem("t1@200", mev("a", 200), mev("b", 170)), mitem("t1@300", mev("a", 300), mev("b", 272)),
           mitem("t1@500", mev("a", 500)), mitem("t1@601", mev("a", 600)), mitem("t1@700", mev("a", 700, frames=10, field="odd"))]
    C.write_reviews(str(tmp_path), {
        "t1@97": mrv("t1@97", "b", "1"), "t1@150": mrv("t1@150", "both", "2"), "t1@200": mrv("t1@200", "a", "3"),
        "t1@300": mrv("t1@300", "neither", "4"), "t1@302": mrv("t1@302", "b", "5"), "t1@500": mrv("t1@500", "a", "6"),
        # given on t1@600's moment, recorded with its events; and an older one for it under a name long gone
        "t1@601": mrv("t1@601", "neither", "8", full), "t1@599": mrv("t1@599", "b", "7", full),
        "t1@700": mrv("t1@700", "a", "9"), "t1@999": mrv("t1@999", "a", "10")})     # t1@999: in no build we have
    said = []
    assert C.carry_reviews(str(tmp_path), old, new, log=said.append) == (1, 7)
    got = {k: r["verdict"] for k, r in C.read_reviews(str(tmp_path)).items()}
    assert got == {"t1@100": "b", "t1@500": "a", "t1@601": "neither"}
    assert C.read_reviews(str(tmp_path))["t1@100"]["events"] == "b:67:line:50-51:1:even"   # recorded from now on
    why = detached_why(tmp_path)
    assert set(why) == {"t1@150", "t1@200", "t1@300", "t1@302", "t1@599", "t1@700", "t1@999"}
    assert why["t1@150"].startswith("no single moment") and why["t1@700"].startswith("no single moment")
    assert why["t1@999"].startswith("the events") and why["t1@599"].startswith("a later verdict")
    assert "Verdicts: 3 kept on their moments (1 following its moment to a new name: the moment's first frame moved)." in said
    assert any("[WARN]" in x and "7 verdict(s) detached" in x for x in said)
    assert any(x.split()[0] == "5" and "no single moment of this build" in x and x.endswith("-- t1 5") for x in said)


# A verdict given on a side-by-side the rebuild places B differently in, by
# more than a frame, was given on pictures that were not the moment's: it is
# detached, to be given again. A frame's difference keeps it.
def test_a_verdict_on_a_pair_placed_again_elsewhere_is_detached(tmp_path):
    old = [dict(mitem("t1@10", mev("b", 340)), offset=335), dict(mitem("t1@20", mev("b", 334)), offset=315)]
    new = [dict(mitem("t1@26", mev("b", 340)), offset=314), dict(mitem("t1@20", mev("b", 334)), offset=314)]
    C.write_reviews(str(tmp_path), {"t1@10": mrv("t1@10", "b", "1"), "t1@20": mrv("t1@20", "neither", "2")})
    assert C.carry_reviews(str(tmp_path), old, new, log=lambda *a: None) == (0, 1)
    assert list(C.read_reviews(str(tmp_path))) == ["t1@20"]
    assert detached_why(tmp_path)["t1@10"].startswith("given on a side-by-side this build places B 21 frames")


# A verdict recorded without lengths and fields (the shorter form) is matched
# through its moment in the build before, when that is the moment: it
# supplies them. Without it they cannot be checked, and the verdict detaches.
def test_a_verdict_in_the_shorter_form_is_checked_through_the_build_before(tmp_path):
    old = [mitem("t1@10", mev("a", 10, frames=3, field="odd")), mitem("t1@20", mev("a", 20))]
    new = [mitem("t1@10", mev("a", 10, frames=3, field="odd")), mitem("t1@20", mev("a", 20, frames=4)),
           mitem("t1@30", mev("a", 30))]
    C.write_reviews(str(tmp_path), {
        "t1@10": mrv("t1@10", "a", "1", "a:10:line:50-51"),     # its moment as it was: kept, upgraded
        "t1@20": mrv("t1@20", "b", "2", "a:20:line:50-51"),     # its moment now four frames long: detached
        "t1@30": mrv("t1@30", "a", "3", "a:30:line:50-51")})    # no moment of that name before: detached
    assert C.carry_reviews(str(tmp_path), old, new, log=lambda *a: None) == (0, 2)
    kept = C.read_reviews(str(tmp_path))
    assert list(kept) == ["t1@10"] and kept["t1@10"]["events"] == "a:10:line:50-51:3:odd"
    why = detached_why(tmp_path)
    assert why["t1@20"].startswith("no single moment") and why["t1@30"].startswith("recorded without")


# A note with no verdict is not a review: the build's last lines count only
# moments with a verdict, and send the reviewer to the page while any lacks one.
def test_the_build_counts_only_moments_with_a_verdict(tmp_path):
    items = [dict(mitem(k, mev("a", f)), overscan=False) for k, f in (("t1@1", 1), ("t1@2", 2))]
    reviews = {"t1@1": mrv("t1@1", "both", "1"), "t1@2": dict(mrv("t1@2", "", "2"), note="look again")}
    lines = C.standing(str(tmp_path), items, reviews)
    assert lines[2:4] == ["   t1      2 to review: 1 with a verdict, 1 open",
                          "Next: review the 1 open moments on the page, then write REPORT.md:"]
    reviews["t1@2"]["verdict"] = "neither"
    assert C.standing(str(tmp_path), items, reviews)[3] == "Next: every moment has a verdict; write REPORT.md:"


# Detached verdicts are kept before they leave the live ones: when their file
# cannot be written, reviews.tsv is left exactly as it was.
def test_a_failed_archive_leaves_the_verdicts_as_they_were(tmp_path):
    C.write_reviews(str(tmp_path), {"t1@5": mrv("t1@5", "both", "1", "a:5:line:50-51:1:even")})
    before = (tmp_path / C.REVIEWS).read_bytes()
    (tmp_path / C.REVIEWS_DETACHED).mkdir()                  # cannot be replaced by a file
    with pytest.raises(OSError):
        C.carry_reviews(str(tmp_path), [], [mitem("t1@6", mev("a", 6))], log=lambda *a: None)
    assert (tmp_path / C.REVIEWS).read_bytes() == before


# The moments and the verdicts joined to them by name go in as one change. A
# rebuild renames the moment of b67 to t1@100 and that of a100 to t1@101, and
# its verdicts follow. Should items.json fail to go in place, the next read --
# the page here -- finishes the change before it reads anything, so t1@100
# never shows a100's moment with b67's verdict.
def test_a_failure_putting_the_moments_in_place_is_finished_before_anything_reads_them(tmp_path, monkeypatch):
    old = [mitem("t1@97", mev("b", 67)), mitem("t1@100", mev("a", 100))]
    new = [mitem("t1@100", mev("b", 67)), mitem("t1@101", mev("a", 100))]
    for i in old + new:
        i.update(n=1, time="x", flagged=i["events"][0]["side"], overscan=False, label_a="A", label_b="B",
                 pair="p.jpg", around="a.jpg")
    (tmp_path / "items.json").write_text(json.dumps(old))
    C.write_reviews(str(tmp_path), {"t1@97": mrv("t1@97", "b", "1"), "t1@100": mrv("t1@100", "neither", "2")})
    real = os.replace
    failed = []

    def replace(src, dst):
        if str(dst).endswith("items.json") and not failed:
            failed.append(dst)
            raise OSError("disk full")
        return real(src, dst)
    monkeypatch.setattr(C.os, "replace", replace)
    with pytest.raises(OSError, match="disk full"):
        C.carry_reviews(str(tmp_path), old, new, log=lambda *a: None, items=new)
    assert failed and (tmp_path / C.COMMIT).exists()
    server = C.serve(str(tmp_path))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        got = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{server.server_address[1]}/api/items").read())
    finally:
        server.shutdown()
        server.server_close()
    assert {i["key"]: (i["events"][0]["frame_own"], i["verdict"]) for i in got} == \
        {"t1@100": (67, "b"), "t1@101": (100, "neither")}
    assert not (tmp_path / C.COMMIT).exists() and not list(tmp_path.glob("*.new"))


# A failure while the change is still being staged leaves every file as it
# was, and nothing staged behind.
def test_a_failure_while_staging_changes_nothing(tmp_path):
    old = [mitem("t1@97", mev("b", 67))]
    new = [mitem("t1@100", mev("b", 67))]
    (tmp_path / "items.json").write_text(json.dumps(old))
    C.write_reviews(str(tmp_path), {"t1@97": mrv("t1@97", "b", "1")})
    before = {f: (tmp_path / f).read_bytes() for f in ("items.json", C.REVIEWS)}
    (tmp_path / "items.json.new").mkdir()                    # cannot be staged
    with pytest.raises(OSError):
        C.carry_reviews(str(tmp_path), old, new, log=lambda *a: None, items=new)
    assert {f: (tmp_path / f).read_bytes() for f in before} == before
    assert not (tmp_path / C.COMMIT).exists() and not (tmp_path / (C.REVIEWS + ".new")).exists()


# The build runs in a process of its own. A rebuild that would put in its
# moments and verdicts while the page is reading them -- the old moments
# read, the new verdicts not yet -- waits until the page has read both, so
# t1@100 shows a100's moment with its own "neither", never b67's "b". A save
# from a page loaded before the rebuild is refused: t1@100 is another moment.
REBUILD = r"""
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("compare_capture_units", sys.argv[1])
C = importlib.util.module_from_spec(spec)
spec.loader.exec_module(C)
d, started = sys.argv[2], pathlib.Path(sys.argv[3])
old, new = json.loads(sys.argv[4]), json.loads(sys.argv[5])
started.touch()
C.carry_reviews(d, old, new, log=lambda *a: None, items=new)
"""


def test_a_rebuild_during_a_page_read_waits_until_the_page_has_read(tmp_path, monkeypatch):
    d = tmp_path / "cmp"
    d.mkdir()
    old = [mitem("t1@97", mev("b", 67)), mitem("t1@100", mev("a", 100))]
    new = [mitem("t1@100", mev("b", 67)), mitem("t1@101", mev("a", 100))]
    for i in old + new:
        i.update(n=1, time="x", flagged=i["events"][0]["side"], overscan=False, label_a="A", label_b="B",
                 pair="p.jpg", around="a.jpg")
    (d / "items.json").write_text(json.dumps(old))
    C.write_reviews(str(d), {"t1@97": mrv("t1@97", "b", "1"), "t1@100": mrv("t1@100", "neither", "2")})
    started, builds = tmp_path / "started", []
    real = C.read_reviews

    def read_reviews(where):
        # The page has read items.json; the build starts, and is given time
        # to put its change in.
        if not builds:
            builds.append(subprocess.Popen([sys.executable, "-c", REBUILD, str(HERE / "compare_capture_units.py"),
                                            str(d), str(started), json.dumps(old), json.dumps(new)]))
            for _ in range(200):
                if started.exists():
                    break
                threading.Event().wait(0.05)
            threading.Event().wait(0.5)
            builds.append(builds[0].poll())
        return real(where)
    monkeypatch.setattr(C, "read_reviews", read_reviews)
    server = C.serve(str(d))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        def shown():
            return {i["key"]: (i["events"][0]["frame_own"], i["verdict"], i["signature"])
                    for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}
        during = shown()
        assert started.exists() and builds[1] is None              # the build was waiting for the page
        assert {k: v[:2] for k, v in during.items()} == {"t1@97": (67, "b"), "t1@100": (100, "neither")}
        assert builds[0].wait(timeout=30) == 0
        assert {k: v[:2] for k, v in shown().items()} == {"t1@100": (67, "b"), "t1@101": (100, "neither")}
        before = (d / C.REVIEWS).read_bytes()
        req = urllib.request.Request(base + "/api/review", json.dumps(
            {"key": "t1@100", "signature": during["t1@100"][2], "verdict": "a", "note": ""}).encode())
        with pytest.raises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(req)
        assert refused.value.code == 409 and "reload the page" in json.loads(refused.value.read())["error"]
        assert (d / C.REVIEWS).read_bytes() == before
    finally:
        server.shutdown()
        server.server_close()
        if builds and builds[0].poll() is None:
            builds[0].kill()


# A moment between two anchors whose offsets differ is searched across both:
# the capture lost frames somewhere in that stretch.
def test_a_moment_between_anchors_is_searched_across_both_offsets():
    anch = [{"a": 0, "offset": 325, "clear": True}, {"a": 900, "offset": 316, "clear": True},
            {"a": 1800, "offset": 316, "clear": False}]
    assert C.anchor_window(anch, 300) == (325, C.MOMENT_REACH + 9)
    assert C.anchor_window(anch, 1500) == (316, C.MOMENT_REACH)       # the unclear anchor is not one
    assert C.a_frame_for_b(anch, 1216 + 316) == 1216


def make_dv(path, select):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001",
                    "-t", "16", "-vf", f"select='{select}',setpts=N/FRAME_RATE/TB", "-an", "-target", "ntsc-dv",
                    "-y", str(path)], check=True)


@pytest.fixture(scope="module")
def captures(tmp_path_factory):
    if not shutil.which("ffmpeg"):
        pytest.skip("ffmpeg makes the captures")
    pytest.importorskip("PIL")
    d = tmp_path_factory.mktemp("captures")
    # B is A from its frame 30 on, less A's frames 300-302: B = A - 30 before
    # them, A - 33 after.
    make_dv(d / "a.dv", "1")
    make_dv(d / "b.dv", "gte(n,30)*not(between(n,300,302))")
    return d


def test_the_second_capture_is_placed_frame_for_frame_where_it_lost_frames(captures, monkeypatch):
    monkeypatch.setattr(C, "ANCHOR_EVERY", 2.0)
    monkeypatch.setattr(C, "FIRST_REACH", 2.0)
    anch = C.anchors(str(captures / "a.dv"), str(captures / "b.dv"), log=lambda *a: None)
    clear = [(x["a"], x["offset"]) for x in anch if x["clear"]]
    assert clear and all(o == (-30 if a < 290 else -33) for a, o in clear if not 290 <= a <= 310), clear
    for first, want in ((100, -30), (200, -30), (400, -33)):
        o, _ = C.place_moment(str(captures / "a.dv"), str(captures / "b.dv"), first, first, *C.anchor_window(anch, first))
        assert o == want, (first, o)
    # Where B lost the frames is found between the anchors either side, and
    # a moment there is guessed on its own side of the loss.
    (j,) = C.jumps(str(captures / "a.dv"), str(captures / "b.dv"), anch)
    assert (j["o1"], j["o2"]) == (-30, -33) and 299 <= j["lo"] <= j["at"] <= j["hi"] <= 304, j
    assert C.anchor_window(anch, j["at"] - 5, [j])[0] == -30 and C.anchor_window(anch, j["at"] + 5, [j])[0] == -33


# B lost A's frames 500-508, in a stretch whose anchors say 40 and 31, and
# B is damaged after the loss: frames unlike anything, and a few that would
# each vote the wrong way. The loss is found where the fewest votes
# disagree, somewhere in the stretch the damage hides, which is kept;
# undamaged, that stretch is the lost frames alone. A moment whose best
# match is not clear is placed by the anchors' offset on its side of the
# loss, never by that unclear best, which can be anywhere in the reach.
def test_a_loss_of_frames_in_damage_is_found_and_an_unclear_match_never_places(monkeypatch):
    import numpy as np
    rng = np.random.default_rng(7)
    size = C.THUMB[0] * C.THUMB[1]
    a = rng.normal(size=(1200, size))
    b = np.concatenate([a[:500], a[509:]])            # B lost A's frames 500-508: B = A + 40 shifts to A + 31
    b = np.concatenate([rng.normal(size=(40, size)), b])
    clean = b.copy()
    for f in range(540, 560):                         # B's frames garbled after the loss
        b[f] = rng.normal(size=size) * 5
    for f in (480, 485, 490):                         # three A frames before it that B shows at the far side
        b[f + 31], b[f + 40] = a[f], rng.normal(size=size) * 5

    def thumbs(dv, first, count):
        src = a if dv == "A" else b
        return src[max(first, 0):first + count], 1.0
    monkeypatch.setattr(C, "thumbs", thumbs)
    assert C.locate_jump("A", "B", 100, 40, 1000, 31) == (515, 500, 529)      # up to B's first clean frame after
    b[:] = clean                                                                # undamaged: the lost frames alone
    assert C.locate_jump("A", "B", 100, 40, 1000, 31) == (505, 500, 509)
    # B begins at A's frame 450 and loses A's 700-702: the stretch to read
    # starts before B does, and is read from B's first frame.
    b = np.concatenate([a[450:700], a[703:]])
    assert C.locate_jump("A", "B", 450, -450, 1000, -453) == (702, 700, 703)
    monkeypatch.setattr(C, "best_offset", lambda *args: (52, 0.5, 0.55))      # an unclear best, far out
    assert C.place_moment("A", "B", 600, 600, 31, 12) == (31, False)
    monkeypatch.setattr(C, "best_offset", lambda *args: (32, 0.1, 0.5))       # a clear one
    assert C.place_moment("A", "B", 600, 600, 31, 12) == (32, True)


# A band event names its band; its rows are those the row-band pass measured.
def test_a_band_event_is_given_the_rows_of_its_band(tmp_path):
    p = tmp_path / "s.json"
    p.write_text(json.dumps({"row_crop_bottom": 8, "events": [
        {"start_frame": 5, "frame_count": 2, "type": "band", "rows": None, "hot_band": 10, "n_bands": 20}]}))
    (e,) = C.scan_events(str(p))
    assert e["rows"] == (230, 252) and e["frames"] == 2


def write_scan(path, events):
    path.write_text(json.dumps({"fps": C.FPS, "events": [
        {"start_frame": f, "start_secs": f / C.FPS, "frame_count": n, "type": t, "rows": list(r) if r else None,
         "field": "even"} for f, n, t, r in events]}))


def still(d, item, which):
    return d / "stills" / C.still_path(item, which)


# The whole round: build places B, groups the moments and draws them; a
# verdict posted to the page is kept in reviews.tsv; the report counts it.
def test_build_review_and_report(captures, tmp_path, monkeypatch):
    monkeypatch.setattr(C, "ANCHOR_EVERY", 2.0)
    monkeypatch.setattr(C, "FIRST_REACH", 2.0)
    d = tmp_path / "cmp"
    (d / "scans").mkdir(parents=True)
    (d / "pairs.tsv").write_text("tape\tlabel_a\tdv_a\tlabel_b\tdv_b\tmask_bottom\n"
                                 f"t1\tsecond unit\t{captures / 'a.dv'}\tfirst unit\t{captures / 'b.dv'}\t10\n")
    # Each capture also flags the tape's head switching on rows 470-471, within
    # the bottom 10 rows pairs.tsv masks: left out.
    write_scan(d / "scans" / "a.scan.json", [(100, 1, "line", (50, 51)), (250, 1, "line", (470, 471)),
                                             (300, 1, "line", (0, 1)), (400, 2, "band", (200, 230))])
    write_scan(d / "scans" / "b.scan.json", [(70, 1, "line", (50, 51)), (220, 1, "line", (470, 471)),
                                             (420, 1, "corrupt", None)])
    (d / "stills" / "t1").mkdir(parents=True)
    (d / "stills" / "t1" / "0009_f5_pair.jpg").write_bytes(b"a moment an earlier build had")
    said = []
    assert C.build(str(d), log=said.append) == 0
    assert any("2 event(s) on the bottom 10 rows (head switching) left out" in x for x in said)
    # It ends with where the review stands, per tape, and what to run next.
    assert said[-5].startswith("Done: 4 moments in") and said[-5].endswith("1 of them in the overscan (counted, not reviewed).")
    assert said[-4] == "   t1      3 to review: 0 with a verdict, 3 open"
    assert said[-3] == "Next: review the 3 open moments on the page, then write REPORT.md:"
    assert said[-2].endswith(f"compare_capture_units.py serve --dir {d}") and said[-1].endswith(f"report --dir {d}")
    assert not (d / "stills" / "t1" / "0009_f5_pair.jpg").exists()
    items = json.loads((d / "items.json").read_text())
    # (A's frame 300 is one of those B lost: B has no picture for it, and it
    # is placed by the loss, before it.)
    assert [(i["first"], i["flagged"], i["offset"], i["overscan"]) for i in items] == \
        [(100, "both", -30, False), (300, "a", -30, True), (400, "a", -33, False), (453, "b", -33, False)]
    over = items.pop(1)                                          # the overscan moment: counted, never drawn
    assert not still(d, over, "pair").exists() and not still(d, over, "around").exists()
    assert items[0]["frame_b"] == 70 and items[2]["frame_b"] == 420
    for i in items:
        assert still(d, i, "pair").stat().st_size > 0 and still(d, i, "around").stat().st_size > 0
    # No label or mark covers a picture: the labels are in a band above each
    # frame, the marks in margins beside it, so the frame's own top-left
    # corner -- where a label would sit -- is the frame.
    import numpy as np
    from PIL import Image
    pair = np.asarray(Image.open(still(d, items[0], "pair")).convert("RGB")).astype(int)
    assert pair.shape == (C.LABEL_BAND + C.H, 2 * (C.W + 2 * C.TICK_MARGIN) + C.PAIR_GAP, 3)
    (frame,) = C.rgb_frames(str(captures / "a.dv"), items[0]["frame_a"], 1)
    shown = pair[C.LABEL_BAND:C.LABEL_BAND + 40, C.TICK_MARGIN:C.TICK_MARGIN + 400]
    assert np.abs(shown - frame[:40, :400].astype(int)).mean() < 4          # JPEG's own error only
    # A redraw draws in a folder of its own: the moments change only in
    # naming it, and the folder they named goes.
    before = json.loads((d / "items.json").read_text())
    assert C.redraw(str(d), log=lambda *a: None) == 0
    after = json.loads((d / "items.json").read_text())
    assert [dict(i, stills="") for i in after] == [dict(i, stills="") for i in before]
    assert after[0]["stills"] != before[0]["stills"]
    assert sorted(x.name for x in (d / "stills" / "t1").iterdir()) == [after[0]["stills"]]
    items = [i for i in after if not i["overscan"]]
    server = C.serve(str(d))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        loaded = {i["key"]: i for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}

        def post(body):
            body = dict(body, signature=loaded[body["key"]]["signature"], stills=loaded[body["key"]]["stills"])
            req = urllib.request.Request(base + "/api/review", json.dumps(body).encode(), {"Content-Type": "application/json"})
            return urllib.request.urlopen(req).status
        assert post({"key": "t1@100", "verdict": "both", "note": "on  the tape"}) == 200
        assert C.read_reviews(str(d))["t1@100"]["events"] == "a:100:line:50-51:1:even;b:70:line:50-51:1:even"
        assert post({"key": "t1@400", "verdict": "neither", "note": ""}) == 200
        with pytest.raises(urllib.error.HTTPError):
            post({"key": "t1@400", "verdict": "maybe", "note": ""})
        got = {i["key"]: (i["verdict"], i["note"]) for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}
        assert got == {"t1@100": ("both", "on the tape"), "t1@300": ("", ""), "t1@400": ("neither", ""), "t1@453": ("", "")}
        assert urllib.request.urlopen(base + "/stills/" + C.still_path(items[0], "pair")).status == 200
        with pytest.raises(urllib.error.HTTPError):
            urllib.request.urlopen(base + "/stills/../pairs.tsv")
    finally:
        server.shutdown()
        server.server_close()
    text = C.report(str(d))
    assert "| **all** | 3 | 0 | 0 | 1 | 1 | 0 | 1 |" in text                   # the visible picture's moments
    # A tape of pairs.tsv with no moments left still has its section, saying so.
    with open(d / "pairs.tsv", "a") as fh:
        fh.write(f"t2\tsecond unit\t{captures / 'a.dv'}\tfirst unit\t{captures / 'b.dv'}\t\n")
    text = C.report(str(d))
    assert "## t2" in text and "No moments: neither capture's scan flagged anything" in text
    assert text.index("## t1") < text.index("## t2")
    assert "Overscan (rows 0-8), not reviewed -- moments the detector flagged: in A only 1, in B only 0, " \
           "in both 0 (1 in all)." in text
    assert "the tape's own (both) 1" in text


def one_moment(d, captures, label_a):
    """A comparison of one moment, t1@100, flagged in both captures."""
    (d / "scans").mkdir(parents=True, exist_ok=True)
    (d / "pairs.tsv").write_text("tape\tlabel_a\tdv_a\tlabel_b\tdv_b\n"
                                 f"t1\t{label_a}\t{captures / 'a.dv'}\tfirst unit\t{captures / 'b.dv'}\n")
    write_scan(d / "scans" / "a.scan.json", [(100, 1, "line", (50, 51))])
    write_scan(d / "scans" / "b.scan.json", [(70, 1, "line", (50, 51))])


# A rebuild draws its stills in a folder of its own. Until its moments go in,
# the page's moments show the stills they were drawn with, and a verdict
# given on them is kept, following its moment. Once they are in, the folder
# the page's stills were in is gone, and a save from the page loaded before
# is refused -- though t1@100's events did not change, the page showed
# other stills (here the rebuild draws another label on them).
def test_a_rebuild_never_draws_over_the_stills_the_page_shows(captures, tmp_path, monkeypatch):
    monkeypatch.setattr(C, "ANCHOR_EVERY", 2.0)
    monkeypatch.setattr(C, "FIRST_REACH", 2.0)
    d = tmp_path / "cmp"
    one_moment(d, captures, "second unit")
    assert C.build(str(d), log=lambda *a: None) == 0
    server = C.serve(str(d))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def get(url):
        return urllib.request.urlopen(base + url).read()

    def post(i, verdict):
        return urllib.request.urlopen(urllib.request.Request(base + "/api/review", json.dumps(
            {"key": i["key"], "signature": i["signature"], "stills": i["stills"], "verdict": verdict,
             "note": ""}).encode())).status
    try:
        (loaded,) = json.loads(get("/api/items"))
        url = "/stills/" + C.still_path(loaded, "pair")
        shown, during = get(url), {}
        real = C.build_tape

        def build_tape(*args, **kw):
            out = real(*args, **kw)                    # the new stills drawn, the moments not yet in
            during.update(still=get(url), saved=post(loaded, "a"))
            return out
        monkeypatch.setattr(C, "build_tape", build_tape)
        one_moment(d, captures, "unit two")
        assert C.build(str(d), log=lambda *a: None) == 0
        assert during == {"still": shown, "saved": 200}
        (now,) = json.loads(get("/api/items"))
        assert (now["key"], now["signature"], now["verdict"]) == (loaded["key"], loaded["signature"], "a")
        assert now["stills"] != loaded["stills"] and get("/stills/" + C.still_path(now, "pair")) != shown
        with pytest.raises(urllib.error.HTTPError) as gone:
            get(url)
        with pytest.raises(urllib.error.HTTPError) as refused:
            post(loaded, "b")
        assert gone.value.code == 404 and refused.value.code == 409
        assert C.read_reviews(str(d))["t1@100"]["verdict"] == "a"
        assert sorted(x.name for x in (d / "stills" / "t1").iterdir()) == [now["stills"]]
    finally:
        server.shutdown()
        server.server_close()


# A redraw whose tape a build changes while it draws puts nothing in: the
# moments stay as the build left them, with their stills, and what the
# redraw drew goes.
def test_a_redraw_overtaken_by_a_build_puts_nothing_in(captures, tmp_path, monkeypatch):
    monkeypatch.setattr(C, "ANCHOR_EVERY", 2.0)
    monkeypatch.setattr(C, "FIRST_REACH", 2.0)
    d = tmp_path / "cmp"
    one_moment(d, captures, "second unit")
    assert C.build(str(d), log=lambda *a: None) == 0
    real, rebuilt = C.write_stills, []

    def write_stills(*args):
        if not rebuilt:
            rebuilt.append(json.loads((d / "items.json").read_text()))
            rebuilt[0][0]["flagged"] = "a"                 # as a build would leave it
            (d / "items.json").write_text(json.dumps(rebuilt[0]))
        return real(*args)
    monkeypatch.setattr(C, "write_stills", write_stills)
    with pytest.raises(SystemExit, match="a build changed the moments of t1"):
        C.redraw(str(d), log=lambda *a: None)
    assert json.loads((d / "items.json").read_text()) == rebuilt[0]
    assert sorted(x.name for x in (d / "stills" / "t1").iterdir()) == [rebuilt[0][0]["stills"]]
    assert still(d, rebuilt[0][0], "pair").exists()


PAGE_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const els = {}, posted = [], keys = [];
let refuse = false;
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() { this.blurred = true; }, innerHTML: '',
    getAttribute(n) { return this[n]; }, offsetLeft: 0, offsetTop: 0, offsetWidth: 0, offsetHeight: 0});
}
const buttons = ['a', 'b', 'both', 'neither', 'unsure'].map(v => {
  const b = {dataset: {v}}; b.classList = {toggle(c, on) { b.on = !!on; }}; return b; });
const lit = () => buttons.filter(b => b.on).map(b => b.dataset.v);
global.document = {getElementById: el, addEventListener(type, f) { if (type === 'keydown') keys.push(f); },
  querySelectorAll: sel => sel === '[data-v]' ? buttons : []};
global.localStorage = {getItem: () => null, setItem() {}};
global.window = {addEventListener() {}};
const item = (k, n, flagged) => ({key: k, tape: 't1', n, time: `00:00:0${n}.000`, flagged, overscan: false,
  what_a: 'line', what_b: '', label_a: 'A', label_b: 'B', pair: 'p.jpg', around: 'a.jpg', placed: true, verdict: '', note: '', signature: 'sig-' + k,
  stills: 'v1'});
const items = [item('k1', 1, 'a'), item('k2', 2, 'both'), Object.assign(item('k9', 9, 'b'), {overscan: true}),
               Object.assign(item('k3', 3, 'b'), {placed: false, first: 600, jump: [580, -9, 576, 585]})];
global.fetch = (url, opts) => {
  if (url === '/api/items') return Promise.resolve({ok: true, json: () => Promise.resolve(items)});
  posted.push(JSON.parse(opts.body));
  return refuse ? Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})})
                : Promise.resolve({ok: true, json: () => Promise.resolve({saved: 'x'})});
};
el('filter').value = 'open';
eval(script);
const wait = () => new Promise(r => setTimeout(r, 20));
const key = k => { for (const f of keys) f({key: k, target: {tagName: 'BODY'}, preventDefault() {}}); };
setTimeout(async () => {
  const out = {start: els.pos.textContent, shownAtStart: lit(), status: els.status.textContent,
               overscan: els.overscan.textContent};
  key('1'); await wait();                                   // k1: A only
  key('ArrowRight'); await wait(); out.moved = els.pos.textContent + ' ' + els.title.textContent.split('  ')[1];
  key('u'); await wait(); out.jumped = els.pos.textContent;  // a jump past k2: nothing recorded for it
  out.unplaced = els.what.textContent.split('\n').pop();
  key('ArrowLeft'); await wait();                           // stepping off k3 records it a false alarm
  key('ArrowLeft'); await wait(); out.back = els.pos.textContent;   // and off k2
  refuse = true; key('4'); await wait(); out.refused = els.status.textContent;
  out.verdictAfterRefusal = items[0].verdict;
  // A side-by-side still (two 720x480 frames and a gap) on a 4K screen's view:
  // as large as fits, each frame at 4:3.
  Object.assign(els.view, {clientWidth: 3840, clientHeight: 1900, scrollLeft: 0, scrollTop: 0});
  Object.assign(els.img, {naturalWidth: 1456, naturalHeight: 480});
  els.img.onload();
  out.fit = [els.img.style.width, els.img.style.height, els.img.style.marginTop];
  out.posted = posted.map(p => [p.key, p.verdict]);
  out.signed = posted.every(p => p.signature === 'sig-' + p.key && p.stills === 'v1');
  out.src = els.img.src;
  // A list keeps its focus through a choice and through up and down, which
  // choose one option after another; a key of the page's leaves it, and does
  // not move it as well; a key with Ctrl, Alt or Cmd is the browser's, never a
// verdict or a box.
  const list = {tagName: 'SELECT', blur() { this.blurred = true; }};
  const press = (key, more) => { const e = Object.assign({key, target: list, prevented: false,
    preventDefault() { this.prevented = true; }}, more); for (const f of keys) f(e); return e.prevented; };
  els.filter.value = 'all'; await els.filter.onchange(); await wait();
  const choosing = [!!els.filter.blurred, press('ArrowDown'), press('ArrowUp'), !!list.blurred];
  const start = els.pos.textContent;
  // Ctrl, Alt or Cmd with a key of the page's -- a number, which gives a
  // verdict or ticks a box -- is the browser's, on the list or off it.
  const saves = posted.length, body = {tagName: 'BODY'};
  const modified = ['1', '2'].flatMap(k => [press(k, {ctrlKey: true}), press(k, {altKey: true}),
                                            press(k, {metaKey: true}), press(k, {ctrlKey: true, target: body})]);
  await wait();
  const shortcuts = {prevented: modified.some(Boolean), blurred: !!list.blurred, saved: posted.length - saves};
  delete list.blurred;
  const left = [press('ArrowRight'), !!list.blurred];
  await wait();
  out.list = {choosing, shortcuts, left, moved: [start, els.pos.textContent]};
  console.log(JSON.stringify(out));
}, 20);
"""


# Keys 1-5 give the verdict at once. A moment with no verdict is shown as a
# false alarm, and stepping past it records it so; a jump records nothing.
# The "not yet reviewed" list holds still while it is worked through; a
# verdict the server refuses goes back to the one it holds.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_the_page_keys_give_verdicts_and_the_list_holds_still(tmp_path):
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", C.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(PAGE_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["start"] == "1 / 3" and out["shownAtStart"] == ["neither"]          # the default, shown
    assert out["overscan"] == ("Overscan (rows 0-8), not shown -- moments the detector flagged on every tape: "
                               "in A only 0, in B only 1, in both 0 (1 in all)")         # k9, not listed
    assert out["status"].startswith("not yet reviewed: a false alarm")
    assert out["moved"] == "2 / 3 00:00:02.000" and out["jumped"] == "3 / 3" and out["back"] == "1 / 3"
    assert out["unplaced"] == ("(B could not be matched exactly here -- the picture too still, or a capture damaged "
                               "around it -- and is placed by the matches either side, which can be a frame or two "
                               "out; B lost 9 frames at about A f580, 20 frames before this moment, and it is placed "
                               "after that loss)")
    assert out["posted"] == [["k1", "a"], ["k3", "neither"], ["k2", "neither"], ["k1", "neither"]]
    assert out["signed"]                                    # each save says which moment, and stills, it was
    assert out["src"] == "/stills/t1/v1/p.jpg"
    assert out["list"] == {"choosing": [False, False, False, False],
                           "shortcuts": {"prevented": False, "blurred": False, "saved": 0}, "left": [True, True],
                           "moved": ["1 / 3", "2 / 3"]}
    assert out["refused"].startswith("not saved") and out["verdictAfterRefusal"] == "a"
    assert out["fit"] == ["3840px", "1424px", "238px"]                # the width filled, 4:3, centred
