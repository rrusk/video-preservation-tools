"""The DVD-side rules search a region of lines (or bands) and frames and
report one candidate. A faint line can carry a higher ratio than a strong
line that meets every threshold, so ranking by ratio before testing the
floor would report the faint one and read DV only in the presence of the
defect. The candidate reported must be the strongest one that passes.
"""
from __future__ import annotations

import importlib.util
import json
import pathlib
import os
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
sys.path.insert(0, str(HERE))
SPEC = importlib.util.spec_from_file_location("judge_dropouts", HERE / "judge_dropouts.py")
CLS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CLS)

DET_SPEC = importlib.util.spec_from_file_location("detect_dropouts", HERE / "detect_dropouts.py")
DET = importlib.util.module_from_spec(DET_SPEC)
DET_SPEC.loader.exec_module(DET)


# A glitch of two bad frames makes three high-YDIF frames: too many for the
# one-frame spike, too few for the corruption run. Measured on
# one tape's capture, frames 148666-148670.
def test_a_two_frame_glitch_is_a_spike_of_two_frames():
    ydif = [0.0, 28.0, 61.2, 65.4, 48.4, 29.7, 24.8]
    yavg = [116.4, 117.0, 150.8, 133.4, 115.1, 113.8, 114.0]
    ev = DET.detect_ydif_spikes(ydif, yavg, DET.YDIF_THRESHOLD_DEFAULT, DET.YAVG_DEV_MIN_DEFAULT)
    assert [(e["start_frame"], e["end_frame"], e["frame_count"], e["type"]) for e in ev] == [(2, 3, 2, "spike")]
    # A one-frame glitch is still one frame.
    one = DET.detect_ydif_spikes([0.0, 28.0, 61.2, 55.0, 29.7, 24.8], [116.4, 117.0, 150.8, 115.1, 113.8, 114.0],
                                 DET.YDIF_THRESHOLD_DEFAULT, DET.YAVG_DEV_MIN_DEFAULT)
    assert [(e["start_frame"], e["frame_count"]) for e in one] == [(2, 1)]
    # Three high frames from camera motion: the luma drifts rather than jumping
    # and coming back -- no spike.
    assert DET.detect_ydif_spikes(ydif, [116.4, 117.0, 124.0, 128.0, 131.0, 132.0, 132.5],
                                  DET.YDIF_THRESHOLD_DEFAULT, DET.YAVG_DEV_MIN_DEFAULT) == []
    # A cut into a brighter shot: the luma jumps and stays -- no spike either.
    assert DET.detect_ydif_spikes(ydif, [116.4, 117.0, 150.8, 152.0, 151.0, 150.5, 150.0],
                                  DET.YDIF_THRESHOLD_DEFAULT, DET.YAVG_DEV_MIN_DEFAULT) == []


# A mark is answered only by an event on its frame (give or take one for the
# player's rounding): an event on the next frame but one is a different frame
# -- the second of two glitches, the start or end of one.
def test_a_mark_is_answered_only_by_an_event_on_its_frame():
    fps = 30000 / 1001
    event = {"start_frame": 148668, "frame_count": 1, "start_secs": 148668 / fps}
    assert REV.covers_mark(event, 148668 / fps, fps)
    assert REV.covers_mark(event, 148667 / fps, fps)                      # one frame: rounding
    assert not REV.covers_mark(event, 148666 / fps, fps)                  # two frames: another frame
    assert REV.covers_mark({"start_frame": 148667, "frame_count": 2}, 148669 / fps, fps)
    assert not REV.covers_mark({"start_frame": 189173, "frame_count": 1}, 189147 / fps, fps)   # "start of glitch"


# A note of a glitch on the DVD alone expects nothing on the DV: nothing
# detected there is what it says, not a miss. The notes are the collection's own.
def test_a_note_of_a_dvd_only_glitch_is_not_a_miss():
    dvd_only = ["Glitch on DVD, none on DV", "Glitch on DVD at 38:11, not on DV",
                "DVD glitch around 41:20 DV time", "DVD glitch"]
    not_dvd_only = ["Seen on 2008 DVD and DV", "Line across DV, not seen on DVD", "Line in DV not in DVD",
                    "On DV, not DVD, start of glitch", "Roughly end of DV glitch",
                    "Two glitches, also at least one one DVD", "1st of a series of minor glitches not on DVD capture",
                    "Previous video both DVD and DV briefly showing", "Minor glitch only on DV",
                    "line across center of screen"]
    assert all(REV.dvd_only_note(n) for n in dvd_only)
    assert not any(REV.dvd_only_note(n) for n in not_dvd_only)


# A faint line on its own -- unlike the lines two above and below in its own
# field, which agree -- is a dropout; combing under motion shifts the whole
# field, so its own field's neighbours agree with it.
def test_an_isolated_line_is_told_from_combing():
    rng = np.random.default_rng(4)
    g = np.clip(100 + rng.normal(0, 2, (480, 720)), 0, 255).astype(np.int16)
    line = g.copy()
    line[239, 20:700] = 60                                    # one dark line, one field
    assert DET.line_isolated(line, 239, DET.LINE_ISOLATION_DEFAULT)
    comb = g.copy()
    comb[1::2, 20:700] = 60                                   # the whole odd field darker: combing
    assert not DET.line_isolated(comb, 239, DET.LINE_ISOLATION_DEFAULT)
    assert not DET.line_isolated(g, 239, DET.LINE_ISOLATION_DEFAULT)      # nothing there


# A frame with part of its picture turned to noise is unlike the frames on
# both sides; a frame of a new shot is like the frames after it.
def test_a_torn_frame_is_unlike_both_sides_and_a_new_shot_is_not():
    rng = np.random.default_rng(5)
    def smooth():
        return np.clip(100 + rng.normal(0, 1, (472, 720)), 0, 255).astype(np.int16)
    torn = smooth()
    torn[200:280, 100:600] = rng.integers(0, 255, (80, 500))
    frames = [smooth() for _ in range(3)] + [torn] + [smooth() for _ in range(3)]
    window = [(k, DET.tile_roughness(g)) for k, g in enumerate(frames)]
    f, n = DET.torn_frame(window)
    assert f == 3 and n >= DET.TORN_TILES_DEFAULT
    # A new, busier shot from the middle frame on: like the frames after it.
    busy = [np.clip(100 + rng.normal(0, 20, (472, 720)), 0, 255).astype(np.int16) for _ in range(4)]
    window = [(k, DET.tile_roughness(g)) for k, g in enumerate([smooth() for _ in range(3)] + busy)]
    assert DET.torn_frame(window)[1] == 0


# A rebuild after a blink judges again only the events whose surroundings
# changed: the drift model over the event, the points and declines within
# BLINK_REACH, the recording breaks reaching it.
def test_a_verdict_is_reused_only_where_nothing_it_rests_on_changed():
    base = {"offset_points": [{"secs": 100.0, "offset": 1.0}, {"secs": 500.0, "offset": 1.0},
                              {"secs": 900.0, "offset": 1.2}], "offset": 1.0}
    blinked = dict(base, offset_points=base["offset_points"][:2] + [{"secs": 700.0, "offset": 1.3}]
                   + base["offset_points"][2:])
    run = lambda m, rec=(), dec=(): {"model": m, "recorded": list(rec), "declined": list(dec)}
    old, new = run(base), run(blinked)
    # The new point changes the model between 500 and 900 s (DV time: secs - offset).
    assert CLS.unchanged_near(old, new, +1, 200.0, 230.0)
    assert not CLS.unchanged_near(old, new, +1, 600.0, 630.0)
    # A point's record changes (a blink contests it) within reach: judged again.
    contested = dict(base, offset_points=[dict(p, contested_by="x") if p["secs"] == 500.0 else p
                                          for p in base["offset_points"]])
    assert not CLS.unchanged_near(old, run(contested), +1, 480.0, 495.0)
    assert CLS.unchanged_near(old, run(contested), +1, 200.0, 230.0)
    # A recording break or a decline reaching the event: judged again.
    assert not CLS.unchanged_near(old, run(base, rec=[(225.0, 226.0)]), +1, 200.0, 230.0)
    assert not CLS.unchanged_near(old, run(base, dec=[{"secs": 216.0, "offset": 1.0}]), +1, 200.0, 230.0)
    assert CLS.unchanged_near(old, run(base, dec=[{"secs": 400.0, "offset": 1.0}]), +1, 200.0, 230.0)


# A verdict is reused only when it would come out the same: every field of
# the event, every judging option, what the record decides for every event
# (frame rate, the lines left out of the bands), the same DV and DVD files,
# the same code.
def test_a_previous_run_lends_verdicts_only_for_the_same_inputs(tmp_path):
    import argparse, os
    dv, dvd = tmp_path / "cap.dv", tmp_path / "dvd.mpg"
    dv.write_bytes(b"dv"); dvd.write_bytes(b"dvd")
    args = argparse.Namespace(bands=10, search_frames=6, context=2.0, min_correlation=0.35, tile_width=540,
                              include_same_picture=False, all_events=False, events="e.json", stills="s",
                              previous="p.json", dvd_side="auto")
    ev = {"type": "band", "start_frame": 100, "frame_count": 1, "hot_band": 3, "n_bands": 20, "plane": "luma",
          "source": "full scan"}
    record = {"judge_hash": CLS.judge_hash(), "judging_options": CLS.judging_options(args),
              "media": {"dv": CLS.media_id(str(dv)), "dvd": CLS.media_id(str(dvd))},
              "record_context": CLS.record_context(30000 / 1001, 8), "recorded_breaks": [], "alignment_points_judged": [], "declined": [],
              "results": [{"event_key": list(CLS.event_key(1, ev)), "verdict": "on DVD", "stills": []}]}
    prev = tmp_path / "verdicts.json"
    prev.write_text(json.dumps(record))
    ctx = CLS.record_context(30000 / 1001, 8)
    got = CLS.previous_run(str(prev), str(dv), str(dvd), args, ctx)
    assert got and CLS.event_key(1, ev) in got[0]
    assert CLS.event_key(1, dict(ev, source="glitches.tsv")) in got[0]                # where it came from: no matter
    for change in ({"hot_band": 4}, {"n_bands": 10}, {"plane": "chroma"}):
        assert CLS.event_key(1, dict(ev, **change)) not in got[0], change
    for option in ("bands", "search_frames", "context", "min_correlation"):
        other = argparse.Namespace(**dict(vars(args), **{option: getattr(args, option) * 2}))
        assert CLS.previous_run(str(prev), str(dv), str(dvd), other, ctx) is None, option
    for other in (CLS.record_context(25.0, 8), CLS.record_context(30000 / 1001, 0)):
        assert CLS.previous_run(str(prev), str(dv), str(dvd), args, other) is None, other
    os.utime(dv, ns=(1, 1))                                                          # the DV replaced at its path
    assert CLS.previous_run(str(prev), str(dv), str(dvd), args, ctx) is None
    # A DVD replaced by another of the same size with its modification time
    # carried across (cp -p, rsync -t): still another file.
    record["media"]["dv"] = CLS.media_id(str(dv))
    prev.write_text(json.dumps(record))
    assert CLS.previous_run(str(prev), str(dv), str(dvd), args, ctx)
    st = os.stat(dvd)
    other = tmp_path / "other.mpg"
    other.write_bytes(b"DVD")
    os.replace(other, dvd)
    os.utime(dvd, ns=(st.st_atime_ns, st.st_mtime_ns))
    assert os.stat(dvd).st_size == st.st_size and os.stat(dvd).st_mtime_ns == st.st_mtime_ns
    assert CLS.previous_run(str(prev), str(dv), str(dvd), args, ctx) is None
    # The judge's own imports, followed: the same set whatever a caller loaded.
    hashed = {os.path.basename(f) for f in CLS.judged_code_files()}
    assert hashed == {"judge_dropouts.py", "detect_dropouts.py", "frame_access.py", "examine_bookmarks.py"}
    h = CLS.judge_hash()
    import build_dropout_findings, decide_dropouts_gui                          # noqa: F401 -- loaded beside it
    assert CLS.judge_hash() == h


# A line event covering one frame of a torn run leaves the rest of the run.
def test_a_torn_run_keeps_the_frames_no_line_event_covers():
    e = {"start_frame": 10, "end_frame": 14, "frame_count": 5, "type": "corrupt", "metric": "TORN"}
    pieces = DET.torn_pieces(e, [{"start_frame": 12, "end_frame": 12}])
    assert [(p["start_frame"], p["end_frame"], p["frame_count"]) for p in pieces] == [(10, 11, 2), (13, 14, 2)]
    assert DET.torn_pieces(e, []) == [e]
    assert DET.torn_pieces(e, [{"start_frame": 9, "end_frame": 15}]) == []


def passes(c):
    score, v, sp, tp = c[:4]
    return v >= 8.0 and sp >= 3.0 and tp >= 3.0


def test_passing_candidate_beats_higher_ratio_that_fails_the_floor():
    faint = (12.0, 4.0, 12.0, 15.0, 100, 0)     # 4 on a nearly flat baseline: ratio 12, under the floor
    strong = (4.0, 50.0, 4.0, 5.0, 76, 0)       # 50 on a textured frame: ratio 4, meets everything
    assert CLS.pick_candidate([faint, strong], passes) == (True, strong)


def test_best_of_several_passing():
    a = (4.0, 50.0, 4.0, 5.0, 76, 0)
    b = (6.0, 40.0, 6.0, 9.0, 78, 1)
    assert CLS.pick_candidate([a, b], passes) == (True, b)


def test_nothing_passes_reports_the_strongest_ratio():
    faint = (12.0, 4.0, 12.0, 15.0, 100, 0)
    weak = (1.2, 3.5, 1.2, 1.3, 76, 0)
    assert CLS.pick_candidate([faint, weak], passes) == (False, faint)


# The drift model's points are on the left file's timeline with offset =
# left - right (blink_compare's convention). Evaluating it at a DV time as if
# that were the DVD's is a ~offset error the docstring accepts for locating,
# and not for placing points at a break.
ALIGN = {"left_file": "x.mpg", "right_file": "y.dv", "offset": 1.0,
         "offset_points": [{"secs": 10.0, "offset": 1.0}, {"secs": 110.0, "offset": 3.0}]}


def test_points_move_to_the_dv_timeline_when_the_dvd_is_left():
    assert CLS.dv_timeline_points(ALIGN, +1) == [(9.0, 1.0), (107.0, 3.0)]
    assert CLS.dv_timeline_points(ALIGN, -1) == [(10.0, 1.0), (110.0, 3.0)]


def test_offset_interpolates_on_the_dv_timeline():
    assert CLS.offset_for_dv(ALIGN, +1, 9.0) == 1.0
    assert abs(CLS.offset_for_dv(ALIGN, +1, 58.0) - 2.0) < 1e-9        # halfway between 9 and 107
    assert CLS.offset_for_dv(ALIGN, +1, 500.0) == 3.0


def anchored(index, dv_last, dvd_last, dv_first, dvd_first, flat=10, clear=True):
    fps = 30000 / 1001
    return {"index": index, "break": {
        "dv_last_good": round(dv_last * fps), "dvd_last_good": dvd_last,
        "dv_first_good": round(dv_first * fps), "dvd_first_good": dvd_first,
        "dv_between_flat": flat, "unambiguous_before": clear, "unambiguous_after": clear,
        "offset_before": dvd_last - dv_last, "offset_after": dvd_first - dv_first}}


def test_break_anchors_become_points_where_the_model_is_wrong():
    fps = 30000 / 1001
    # A break at DV 50 s: the DVD's offset steps from +1.5 to +0.5 there,
    # where the model interpolates +1.8.
    results = [anchored(7, 50.0, 51.5, 52.0, 52.5)]
    out, added = CLS.alignment_with_anchors(ALIGN, +1, results, fps)
    assert [(a["which"], round(a["offset"], 3)) for a in added] == [("before", 1.5), ("after", 0.5)]
    secs = [p["secs"] for p in out["offset_points"]]
    assert secs == sorted(secs) and 51.5 in secs and 52.5 in secs      # the left file's times
    assert ALIGN["offset_points"] == [{"secs": 10.0, "offset": 1.0}, {"secs": 110.0, "offset": 3.0}]
    assert added[0]["point"] in out["offset_points"]


def test_no_point_from_ordinary_footage_or_an_ambiguous_anchor():
    fps = 30000 / 1001
    _, added = CLS.alignment_with_anchors(ALIGN, +1, [anchored(1, 50.0, 51.5, 52.0, 52.5, flat=0)], fps)
    assert added == []
    _, added = CLS.alignment_with_anchors(ALIGN, +1, [anchored(2, 50.0, 51.5, 52.0, 52.5, clear=False)], fps)
    assert added == []


# A line event on the picture's own edge never reaches the landmarks: the
# scene filter sets it aside, so its match proposes nothing. One kept as a
# possible dropout -- a dropout beside a rail, in its own rows or sharing a
# span with it -- is judged and may propose.
def test_only_a_line_kept_from_the_scene_filter_can_propose_a_point():
    fps = 30000 / 1001
    defect = {"index": 21, "dv_secs": 58.0, "match": {"unique": True, "dvd_secs": 58.5}, "alignment": "ok",
              "verdict": "on DVD", "break": None}
    _, added = CLS.alignment_with_anchors(ALIGN, +1, [defect], fps)
    assert [(a["which"], a["event"]) for a in added] == [("defect", 21)]          # the model says +2.0 there
    base = scene_frames(3)
    rail = base()
    rail[202:204, 100:600] = 220
    struck = rail.copy()
    struck[200, 100:600] = 40
    for span in ((200, 201), (200, 203)):
        assert not CLS.scene_detail({-1: rail.copy(), 0: struck, 1: rail.copy()}, span)[0]
    assert CLS.scene_detail({-1: rail.copy(), 0: rail, 1: rail.copy()}, (199, 204))[0]


def test_no_point_where_the_model_is_already_right():
    fps = 30000 / 1001
    _, added = CLS.alignment_with_anchors(ALIGN, +1, [anchored(3, 58.0, 60.0, 60.0, 62.0)], fps)
    assert added == []


def test_both_anchors_go_in_when_one_side_steps():
    # A break where the model is right before it (+2.0 at DV 58 s) and
    # wrong after: the agreeing anchor is added too, a tenth of a second
    # before the other, so the model steps between them instead of ramping
    # from the corrected side back to the point 50 s on.
    fps = 30000 / 1001
    out, added = CLS.alignment_with_anchors(ALIGN, +1, [anchored(4, 58.0, 60.0, 58.4, 60.1)], fps)
    assert [(a["which"], round(a["offset"], 3)) for a in added] == [("before", 2.0), ("after", 1.7)]
    assert abs(CLS.offset_for_dv(out, +1, 57.0) - 1.98) < 0.02          # still the old model before the break
    assert abs(CLS.offset_for_dv(out, +1, 58.4) - 1.7) < 1e-9           # the step, at the first good frame after
    assert abs(CLS.offset_for_dv(out, +1, 80.0) - 2.278) < 0.01         # then the ramp to the next point (3.0 at DV 107)
    # A point already there (a tenth of a second is the same moment) stands
    # in for the anchor; the other anchor of the same break is not "there".
    out, added = CLS.alignment_with_anchors(out, +1, [anchored(4, 58.0, 60.0, 58.4, 60.1)], fps)
    assert added == []


# build_dropout_findings.py: two records are one event only when they agree on
# rows as well as moment; a rebuild carries the review column forward by
# event identity; a thumbnail run that would start before the tape shortens
# rather than shifts.
REV_SPEC = importlib.util.spec_from_file_location("build_dropout_findings", HERE / "build_dropout_findings.py")
REV = importlib.util.module_from_spec(REV_SPEC)
REV_SPEC.loader.exec_module(REV)


def alignment_review_fixture(tmp_path):
    root = tmp_path / "review"
    updates = root / "alignment"
    tape = root / "tape"
    pair = tmp_path / "pair.annotations"
    updates.mkdir(parents=True)
    tape.mkdir()
    pair.mkdir()
    archive = pair / "alignment.json"
    base = {"left_file": "dvd.mpg", "right_file": "capture.dv", "offset": 1.0,
            "offset_points": [{"secs": 1.0, "offset": 1.0}]}
    point = {"secs": 11.2, "offset": 1.2, "saved_at": "2026-09-22T00:00:00Z",
             "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #7"}
    archive.write_text(json.dumps(base), encoding="utf-8")
    staged = tape / "alignment_update.json"
    staged.write_text(json.dumps({**base, "offset_points": base["offset_points"] + [point]}), encoding="utf-8")
    still = tape / "tape_00-00-10.000_field.png"
    still.write_bytes(b"not a real PNG; the test viewer is stubbed")
    verdicts = {
        "dv": "capture.dv", "dvd": "dvd.mpg", "alignment": str(archive), "dv_fps": 30.0,
        "alignment_points_added": [{"event": 7, "which": "defect", "point": point,
                                    "dv_secs": 10.0, "dvd_secs": 11.2,
                                    "offset": 1.2, "model": 1.0}],
        "results": [{"index": 7, "stills": [still.name]}],
    }
    verdicts_path = tape / "verdicts.json"
    verdicts_path.write_text(json.dumps(verdicts), encoding="utf-8")
    target = updates / "pair.alignment.json"
    REV.publish_alignment_update(str(staged), str(target), str(archive), str(archive), str(verdicts_path))
    return root, archive, target, point, still.name


def test_alignment_proposal_freezes_the_evidence_without_changing_the_archive(tmp_path):
    root, archive, target, point, still_name = alignment_review_fixture(tmp_path)
    assert target.is_file()
    assert json.loads(target.read_text(encoding="utf-8"))["offset_points"] == [{"secs": 1.0, "offset": 1.0}]
    assert json.loads(archive.read_text(encoding="utf-8"))["offset_points"] == [{"secs": 1.0, "offset": 1.0}]
    review = Path(REV.review_dir_for(str(target)))
    manifest = json.loads((review / "manifest.json").read_text(encoding="utf-8"))
    assert manifest["alignment"] == str(target)
    assert manifest["archive_alignment"] == str(archive)
    assert manifest["points"][0]["point"] == point
    proposed = json.loads((review / "proposal.json").read_text(encoding="utf-8"))
    assert proposed["offset_points"][-1] == point
    assert (review / still_name).is_file()


# An accepted point changes nothing until the tape is judged again, and once
# the last point is decided the plan has no Step 0 to carry that reminder.
# A build proposes every point it measures, answered or not, so the count
# of what is left to decide has to leave out both kinds of answer.
def ev(kind, frame, rows=None, n=1, source="", band=None):
    fps = 30000 / 1001
    e = {"type": kind, "start_frame": frame, "frame_count": n, "start_secs": frame / fps,
         "end_secs": (frame + n) / fps, "source": source}
    if rows:
        e["rows"] = rows
    if band is not None:
        e["hot_band"] = band
    return e


def test_merge_is_the_same_frames_and_the_same_place():
    a = ev("line", 300, [20, 21], source="full scan")
    same = ev("line", 301, [18, 23], source="glitches.tsv 10.0: y")       # a frame off, overlapping rows
    far_rows = ev("line", 300, [400, 401], source="glitches.tsv 10.0: x") # same frame, other end of the picture
    later = ev("line", 312, [20, 21], source="full scan")                 # same rows, 0.4 s later: another hairline
    out = REV.merge([a, same, far_rows, later])
    assert [(e["start_frame"], e["rows"][0], e["source"]) for e in out] == [
        (300, 20, "full scan; glitches.tsv 10.0: y"), (300, 400, "glitches.tsv 10.0: x"), (312, 20, "full scan")]


def test_merge_field_events_by_band_and_whole_frame_events_by_overlap():
    assert len(REV.merge([ev("field", 100, band=2), ev("field", 101, band=2)])) == 1
    assert len(REV.merge([ev("field", 100, band=2), ev("field", 101, band=5)])) == 2
    assert len(REV.merge([ev("blank", 100, n=30), ev("blank", 110, n=5)])) == 1        # inside the first
    assert len(REV.merge([ev("blank", 100, n=5), ev("blank", 112, n=5)])) == 2         # seven frames apart


def test_reviews_carry_over_one_to_one_by_kind_frame_and_rows():
    old = [{"type": "line", "dv_frame": "1000", "rows": "20-21", "review": "confirmed-dv-only"},
           {"type": "blank", "dv_frame": "1000", "rows": "", "review": "normal-scene"},
           {"type": "line", "dv_frame": "5000", "rows": "10-11", "review": ""}]
    new = [{"type": "line", "dv_frame": "1000", "rows": "400-401", "review": ""},   # same frame, other rows
           {"type": "line", "dv_frame": "1001", "rows": "19-22", "review": ""},     # the reviewed line, a frame off
           {"type": "line", "dv_frame": "1002", "rows": "20-21", "review": ""},     # a second copy must not get it too
           {"type": "blank", "dv_frame": "1000", "rows": "", "review": ""},
           {"type": "line", "dv_frame": "5000", "rows": "10-11", "review": ""}]
    assert REV.carry_reviews(old, new) == 2
    assert [r["review"] for r in new] == ["", "confirmed-dv-only", "", "normal-scene", ""]


@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_thumbnails_before_the_start_shorten_the_run(tmp_path):
    # Three raw NTSC DV frames: the reader must return rows for frames 0 and
    # 1 when asked for frames -3..1, not five rows of whatever is at the
    # start of the file.
    import subprocess
    dv = tmp_path / "t.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i",
                    "testsrc2=size=720x480:rate=30000/1001", "-frames:v", "3", "-c:v", "dvvideo",
                    "-pix_fmt", "yuv411p", "-f", "dv", str(dv)], check=True)
    assert CLS.dv_thumbnails(str(dv), -3, 5).shape[0] == 2
    assert CLS.dv_thumbnails(str(dv), -3, 2).shape[0] == 0


def test_reviews_do_not_swap_when_the_queue_order_changes():
    old = [{"type": "line", "dv_frame": "1000", "rows": "20-21", "review": "confirmed-dv-only"},
           {"type": "line", "dv_frame": "1002", "rows": "20-21", "review": "normal-scene"}]
    new = [{"type": "line", "dv_frame": "1002", "rows": "20-21", "review": ""},
           {"type": "line", "dv_frame": "1000", "rows": "20-21", "review": ""}]
    assert REV.carry_reviews(old, new) == 2
    assert [r["review"] for r in new] == ["normal-scene", "confirmed-dv-only"]


# A dropout compensator fills a lost stretch of a line with the same field's
# line before it: the filled line is a copy of the line two rows up, unlike
# both lines beside it, in one row of an otherwise smooth neighbourhood. A
# pan combs every row of a field alike -- each line matches the one two rows
# up and differs from the lines beside -- and must not read as a fill.
def frames_of(picture, n=5):
    import numpy as np
    return np.stack([picture] * n).astype(np.uint8)


def smooth_picture():
    import numpy as np
    y = np.full((480, 720), 200, dtype=np.int16)
    y[137:141] = 60                         # a dark shadow line on rows 137-140
    y[131:137] = 170
    return y


class Args:
    dvd_line_rows = 3


def test_compensator_fill_is_found_where_a_line_copies_the_line_above():
    y = smooth_picture()
    y[142, 560:720] = y[140, 560:720]       # row 140 is the shadow's last row; 142 copies it over 160 px
    fill = CLS.compensator_fill(frames_of(y), 0, 4, (142, 143), 3, Args())
    assert fill is not None
    row, x0, n, up, beside, off = fill
    assert row == 142 and 552 <= x0 <= 568 and n >= 140 and up < 1.0 and beside > 100 and off == 0


def test_compensator_fill_ignores_a_pan_that_combs_every_row():
    import numpy as np
    y = smooth_picture()
    x = np.arange(720)
    y[:, :] = np.where((x // 20) % 2 == 0, 200, 60)[None, :]     # vertical stripes...
    y[1::2] = np.roll(y[1::2], 12, axis=1)                        # ...the odd field 12 px over: a pan
    assert CLS.compensator_fill(frames_of(y), 0, 4, (142, 143), 3, Args()) is None


# Damage a band wide falls between the two other rules: no single line stands
# out of the frame's other lines, and the band is too narrow to lift the
# frame's median. Taken together the rows show it -- but so does an object
# combing as it moves, which is told apart by how long the lift lasts.
def band_disp(peak_frames, peak=10.0, base=3.0, frames=20, pairs=236, lo=39, hi=53):
    import numpy as np
    d = np.full((frames, pairs), base)
    d[:, lo:hi + 1] = base
    for f in peak_frames:
        d[f, lo:hi + 1] = peak
    return d


def test_a_band_lifted_for_one_frame_is_a_dropout():
    lift = CLS.band_lift(band_disp([10]), 7, 13, (78, 107))
    level, temporal, local, off = lift
    assert level == 10.0 and off == 0
    assert temporal > CLS.DVD_BAND_JUMP and local > CLS.DVD_BAND_LOCAL
    assert level >= CLS.DVD_BAND_FLOOR


def test_a_band_combing_while_an_object_moves_is_not():
    # The same lift held across the event and the frames either side: the
    # window rises with it and nothing stands out locally.
    lift = CLS.band_lift(band_disp([8, 9, 10, 11, 12]), 7, 13, (78, 107))
    level, temporal, local, _ = lift
    assert level == 10.0                      # as strong as the dropout
    assert local < CLS.DVD_BAND_LOCAL         # but it was there the frame before and after


def test_a_band_lift_too_faint_to_call():
    level, temporal, local, _ = CLS.band_lift(band_disp([10], peak=6.0, base=1.5), 7, 13, (78, 107))
    assert temporal > CLS.DVD_BAND_JUMP and local > CLS.DVD_BAND_LOCAL
    assert level < CLS.DVD_BAND_FLOOR         # the floor is what rejects it


def test_band_rows_outside_the_picture():
    assert CLS.band_lift(band_disp([10]), 7, 13, (900, 910)) is None
    assert CLS.band_lift(band_disp([10]), 30, 40, (78, 107)) is None    # frames outside the window


def test_the_band_rule_covers_the_gap_between_the_other_two():
    # A line event is judged as a band only where neither other rule reaches:
    # wider than a compensator's fill, narrower than a whole damaged field.
    assert CLS.DVD_COPY_MAX_ROWS < CLS.DVD_BAND_MIN_ROWS <= CLS.DVD_WHOLE_MIN_ROWS


def test_compensator_fill_needs_a_run_not_a_speck():
    y = smooth_picture()
    y[142, 600:630] = y[140, 600:630]       # 30 px: under DVD_COPY_MIN_RUN
    assert CLS.compensator_fill(frames_of(y), 0, 4, (142, 143), 3, Args()) is None


# The two plans list the same RECAPTURE moments; a decision marked in either
# is carried to both, the plan edited last believed where they differ, and
# a tape heading that counts its moments keeps its decisions when the count
# changes. The boxes are the actions open to a moment, so a rebuild carries
# a mark onto whatever boxes the item offers then.
REVIEW = """# How to review this

## Step 2 -- Is any tape worth recapturing?  (RECAPTURE stills)

- tapeA  00:01:30.724  line rows 122-123 (1 frame(s)) -- [rows](x.png)
  - found by: scan
{d1}
- tapeA  00:27:50.644  line rows 140-141 (1 frame(s)) -- [rows](y.png)
  - found by: notes
{d2}

## Step 3 -- Which on-tape single-field damage is worth repairing?  (REPAIR stills)

- tapeA  00:40:11.900  line rows 10-11 (1 frame(s)) -- [rows](z.png)
{d3}
"""
RECAPTURE = """# Recaptures, tape by tape

## tapeA  -- {count}

- 00:01:30.724  line rows 122-123 (1 frame(s)) -- [rows](tapeA/x.png)
  - donor: none
{d1}
- 00:27:50.644  line rows 140-141 (1 frame(s)) -- [rows](tapeA/y.png)
  - donor: none
{d2}

## Nothing to recapture

- tapeB: donors: none
"""
BLANK = "\n".join(REV.decide_block())
REPAIR = "\n".join(REV.decide_block(dec=REV.Decision(("repair",), "")))
IGNORE_WHY = "\n".join(REV.decide_block(dec=REV.Decision(("ignore",), "five frames of nothing")))


def test_the_boxes_are_the_actions_open_to_the_moment():
    # One order on every item, whatever it proposes -- a box stays where it
    # was from one finding to the next -- ending in the alignment box. What
    # the item proposes is marked, not moved.
    plain = ("recapture", "repair", "ignore", "undecided", "misaligned")
    for action in ("recapture", "repair", "missed", "minor", "accept", "inspect"):
        assert REV.decide_actions({"action": action}) == plain
    assert REV.decide_actions({"action": "splice"}) == ("splice",) + plain
    # Another capture holds the moment: splice is open to any finding, in its place.
    donor = {"donor_file": "/x/other.dv", "donor_time": "00:00:10.977"}
    for action in ("minor", "inspect", "repair", "splice"):
        assert REV.decide_actions({"action": action, **donor}) == ("splice",) + plain
    assert REV.decide_actions({"action": "repair", "donor_file": "", "donor_time": ""}) == plain   # no moment
    assert [REV.proposed_box({"action": a}) for a in ("splice", "recapture", "repair", "minor", "accept",
                                                       "dismiss", "inspect", "missed")] == \
        ["splice", "recapture", "repair", "ignore", "ignore", "ignore", None, None]
    assert REV.decide_block(REV.decide_actions({"action": "inspect"}), REV.Decision(("repair", "misaligned"), "")) == [
        "  - decide: [ ] recapture  [x] repair  [ ] ignore  [ ] undecided  [x] misaligned", "  - note:"]
    assert REV.decide_block() == ["  - decide: [ ] recapture  [ ] repair  [ ] ignore", "  - note:"]
    assert REV.decide_block(("splice", "recapture", "repair", "ignore"),
                            REV.Decision(("repair",), "donor corrupt where he writes")) == [
        "  - decide: [ ] splice  [ ] recapture  [x] repair  [ ] ignore",
        "  - note: donor corrupt where he writes"]


def test_a_mark_the_item_no_longer_offers_goes_to_the_note():
    # "agree" ticks what the item proposes; a splice whose donor is gone,
    # and the old "disagree", are said in the note rather than dropped.
    assert REV.decide_block(dec=REV.Decision(("agree",), ""), proposed="recapture") == [
        "  - decide: [x] recapture  [ ] repair  [ ] ignore", "  - note:"]
    # Where the proposal is not known, "agree" is not guessed: it goes to the note.
    assert REV.decide_block(dec=REV.Decision(("agree",), "")) == [
        "  - decide: [ ] recapture  [ ] repair  [ ] ignore", "  - note: (marked agree under the earlier labels)"]
    assert REV.decide_block(dec=REV.Decision(("splice",), "clean donor")) == [
        "  - decide: [ ] recapture  [ ] repair  [ ] ignore",
        "  - note: (marked splice under the earlier labels) clean donor"]


def test_a_note_with_no_box_ticked_is_kept(tmp_path):
    p = tmp_path / "REVIEW_PLAN.md"
    p.write_text(REVIEW.format(d1=BLANK + "  still deciding", d2=BLANK, d3=BLANK))
    assert REV.plan_decisions(str(p)) == {
        "tapeA  00:01:30.724  line rows 122-123 (1 frame(s))": REV.Decision((), "still deciding")}


def write_plans(root, review, recapture):
    import os
    import time
    (root / "REVIEW_PLAN.md").write_text(review)
    (root / "RECAPTURE_PLAN.md").write_text(recapture)
    os.utime(root / "RECAPTURE_PLAN.md", (time.time() + 5, time.time() + 5))   # edited last


def test_a_decision_follows_its_event_between_steps(tmp_path):
    # A rebuild refiles an item whenever its action changes -- Step 2 to
    # Step 1 once a donor is found, to Step 3 once the DVD shares the
    # damage. The decision is about the moment, so it goes with it.
    step2 = REVIEW.format(d1=REPAIR, d2=BLANK, d3=BLANK)
    (tmp_path / "REVIEW_PLAN.md").write_text(step2)
    moved = step2.replace("## Step 2 -- Is any tape worth recapturing?  (RECAPTURE stills)",
                          "## Step 1 -- DV-only defects another capture is clean at  (SPLICE stills)")
    REV.write_decided(str(tmp_path / "REVIEW_PLAN.md"),
                      moved.replace(REPAIR, BLANK).split("\n"), None)
    assert REPAIR in (tmp_path / "REVIEW_PLAN.md").read_text()


def test_a_decision_survives_the_boxes_changing_with_the_step(tmp_path):
    # Moved into Step 1 the item offers a splice box it did not before; the
    # mark is carried onto the boxes it offers now.
    (tmp_path / "REVIEW_PLAN.md").write_text(REVIEW.format(d1=REPAIR, d2=BLANK, d3=BLANK))
    spliceable = "\n".join(REV.decide_block(("splice", "recapture", "repair", "ignore")))
    moved = REVIEW.format(d1=spliceable, d2=BLANK, d3=BLANK).replace(
        "## Step 2 -- Is any tape worth recapturing?  (RECAPTURE stills)",
        "## Step 1 -- DV-only defects another capture is clean at  (SPLICE stills)")
    REV.write_decided(str(tmp_path / "REVIEW_PLAN.md"), moved.split("\n"), None)
    assert "  - decide: [ ] splice  [ ] recapture  [x] repair  [ ] ignore" \
        in (tmp_path / "REVIEW_PLAN.md").read_text()


def test_a_mark_in_either_plan_reaches_both(tmp_path):
    write_plans(tmp_path, REVIEW.format(d1=REPAIR, d2=BLANK, d3=BLANK),
                RECAPTURE.format(count="2 moments", d1=BLANK, d2=IGNORE_WHY))
    decisions = REV.shared_decisions(str(tmp_path))
    repair, ignore = REV.Decision(("repair",), ""), REV.Decision(("ignore",), "five frames of nothing")
    assert decisions == {"tapeA  00:01:30.724  line rows 122-123 (1 frame(s))": repair,
                         "tapeA  00:27:50.644  line rows 140-141 (1 frame(s))": ignore}
    # Regenerated with the count changed and the marks applied, both plans carry both.
    REV.write_decided(str(tmp_path / "RECAPTURE_PLAN.md"),
                      RECAPTURE.format(count="1 moment", d1=BLANK, d2=BLANK).split("\n"), decisions)
    REV.write_decided(str(tmp_path / "REVIEW_PLAN.md"),
                      REVIEW.format(d1=BLANK, d2=BLANK, d3=BLANK).split("\n"), decisions)
    assert (tmp_path / "RECAPTURE_PLAN.md").read_text() == RECAPTURE.format(count="1 moment", d1=REPAIR, d2=IGNORE_WHY)
    assert (tmp_path / "REVIEW_PLAN.md").read_text() == REVIEW.format(d1=REPAIR, d2=IGNORE_WHY, d3=BLANK)


def test_the_plan_edited_last_wins_a_disagreement(tmp_path, capsys):
    write_plans(tmp_path, REVIEW.format(d1=REPAIR, d2=BLANK, d3=BLANK),
                RECAPTURE.format(count="2 moments", d1=IGNORE_WHY, d2=BLANK))
    assert REV.shared_decisions(str(tmp_path))["tapeA  00:01:30.724  line rows 122-123 (1 frame(s))"] \
        == REV.Decision(("ignore",), "five frames of nothing")
    assert "the plans disagree" in capsys.readouterr().out


def test_the_two_plans_key_an_event_the_same_way(tmp_path):
    # RECAPTURE_PLAN.md names the tape in the heading and REVIEW_PLAN.md on
    # the item; both must resolve to one identity or the mirroring silently
    # does nothing.
    write_plans(tmp_path, REVIEW.format(d1=BLANK, d2=BLANK, d3=BLANK),
                RECAPTURE.format(count="2 moments", d1=REPAIR, d2=BLANK))
    assert set(REV.shared_decisions(str(tmp_path))) == \
        {"tapeA  00:01:30.724  line rows 122-123 (1 frame(s))"}


def test_the_tape_list_at_the_foot_is_not_an_event(tmp_path):
    write_plans(tmp_path, REVIEW.format(d1=BLANK, d2=BLANK, d3=BLANK),
                RECAPTURE.format(count="2 moments", d1=BLANK, d2=BLANK))
    assert REV.shared_decisions(str(tmp_path)) == {}


# A corruption burst has no flat frames, so the signal-loss rule does not
# reach it and the frame-difference rule cannot separate it from motion in
# busy footage. Only one direction is a verdict: a DVD carrying ordinary
# pictures across frames the DV is disturbed over did not read the
# disturbance off the tape. Both disturbed together settles nothing -- a pan
# past a chain-link fence disturbs both transfers exactly as corruption does.
def test_the_dvd_carrying_pictures_across_makes_it_this_playbacks():
    assert CLS.disturbance_verdict(30, 0) == "DV only"
    assert CLS.disturbance_verdict(8, 2) == "DV only"


def test_both_transfers_disturbed_is_not_a_verdict():
    assert CLS.disturbance_verdict(30, 30) is None
    assert CLS.disturbance_verdict(22, 29) is None
    assert CLS.disturbance_verdict(8, 4) is None
    assert CLS.disturbance_verdict(8, 3) is None


def test_a_burst_too_short_to_count():
    assert CLS.disturbance_verdict(1, 0) is None
    assert CLS.disturbance_verdict(0, 0) is None


def test_every_countable_burst_can_reach_the_dv_only_verdict():
    for dv in range(CLS.BREAK_MIN_DISTURBED, 12):
        assert CLS.disturbance_verdict(dv, 0) == "DV only"


# Two transfers of the same frame do not line up pixel for pixel: the DVD's
# frame falls between two DV frames and its fields are resampled, shifting
# edges about a pixel. Compared pixel to pixel that reads as a difference
# over much of a textured picture, so the same-picture test could only fire
# on dark or flat content. Each pixel is judged against what the other frame
# holds around it instead.
def picture(seed=0, shape=(64, 80)):
    import numpy as np
    return np.random.default_rng(seed).integers(0, 255, shape, dtype=np.uint8)


def test_a_frame_does_not_differ_from_itself():
    assert CLS.picture_differs(picture(), picture()) == 0.0


def stripes(rows=64, cols=80, period=2):
    """Horizontal stripes: the pattern runs down the rows, so rolling it by
    one row is the shift a field phase difference produces."""
    import numpy as np
    return np.where((np.arange(rows) // period) % 2 == 0, 255, 0).astype(np.uint8)[:, None].repeat(cols, 1)


def test_a_one_pixel_shift_is_forgiven():
    import numpy as np
    # Two crops of the same stripes a row apart -- sliced rather than rolled,
    # so neither wraps a stripe round to the far edge.
    tall = stripes(rows=66)
    a, b = tall[1:-1], tall[0:-2]
    # Pixel to pixel every stripe differs by the full range...
    assert float((np.abs(a.astype(int) - b.astype(int)) > CLS.SAME_PICTURE_LEVEL).mean()) >= 0.5
    # ...and against the neighbourhood, only the last row does, where the
    # neighbourhood runs off the picture and the row beyond is not there.
    assert CLS.picture_differs(a, b) <= 1 / a.shape[0]


def test_a_different_picture_still_differs():
    import numpy as np
    x = stripes()
    assert CLS.picture_differs(x, np.zeros_like(x)) > 0.4


def test_a_patch_of_garbage_is_seen_either_way_round():
    # The block a thumbnail cannot see, in whichever transfer carries it:
    # the comparison is the worse of the two directions.
    import numpy as np
    a = np.full((64, 80), 100, dtype=np.uint8)
    b = a.copy()
    b[20:40, 20:40] = 250
    assert CLS.picture_differs(a, b) > 0.05
    assert CLS.picture_differs(b, a) == CLS.picture_differs(a, b)


def test_the_tolerance_is_the_level_not_the_neighbourhood():
    # A shift is forgiven; a level change over the whole picture is not.
    import numpy as np
    a = picture(1)
    assert CLS.picture_differs(a, np.clip(a.astype(int) + 100, 0, 255).astype(np.uint8)) > 0.3


# A donor event counts as the same defect only where it falls on the event's
# own frames in the donor, [fd, fd + n - 1]. Widening that by a frame either
# side turns a neighbouring defect into agreement between two playbacks,
# which drops the recapture -- the one conclusion here that looking again
# cannot undo.
def test_a_donor_defect_on_the_events_frames_is_the_same_defect():
    assert REV.on_event_frames(100, 100, 100, 1)            # the single frame itself
    assert REV.on_event_frames(98, 100, 100, 1)             # running into it
    assert REV.on_event_frames(100, 103, 100, 1)            # running out of it
    assert REV.on_event_frames(101, 101, 100, 3)            # inside a three frame event
    assert REV.on_event_frames(95, 110, 100, 3)             # spanning it


def test_a_donor_defect_beside_the_event_is_not():
    assert not REV.on_event_frames(99, 99, 100, 1)          # the frame before
    assert not REV.on_event_frames(101, 101, 100, 1)        # the frame after
    assert not REV.on_event_frames(103, 105, 100, 3)        # just past a three frame event
    assert not REV.on_event_frames(96, 99, 100, 3)          # just before one


# With several --donor captures, the answer reported must be the one that
# can be taken furthest, not the first that happened to find nothing: an
# uncertain answer from one donor must not hide a certain one from the next,
# in either direction.
def donor(pinned, same_frame, name="d", clean=None):
    """A donor answer. `clean` -- nothing found near the moment at all --
    is independent of `same_frame`: a hit near the event but off its own
    frames is not clean and not same_frame, and for an unpinned donor that
    is the only thing that can be told, since the frames are uncertain."""
    return {"donor": name, "pinned": pinned, "same_frame": same_frame,
            "clean": (not same_frame) if clean is None else clean}


def test_a_pinned_clean_donor_wins():
    assert REV.donor_rank(donor(True, False)) == 0
    assert REV.pick_donor([donor(False, False, "unpinned"), donor(True, False, "pinned")])["donor"] == "pinned"


def test_an_unpinned_clean_donor_does_not_hide_a_pinned_one():
    # The case the review found: the first donor finds nothing but could not
    # be pinned, so it settles nothing and the next must still be examined.
    picked = REV.pick_donor([donor(False, False, "first"), donor(True, True, "second")])
    assert picked["donor"] == "second" and picked["pinned"]


def test_a_later_unpinned_donor_does_not_overwrite_a_pinned_one():
    picked = REV.pick_donor([donor(True, True, "first"), donor(False, False, "second")])
    assert picked["donor"] == "first"


def test_shared_damage_keeps_looking_for_a_clean_donor():
    picked = REV.pick_donor([donor(True, True, "damaged"), donor(True, False, "clean")])
    assert picked["donor"] == "clean"


def test_the_earliest_donor_wins_where_two_rank_alike():
    assert REV.pick_donor([donor(True, True, "first"), donor(True, True, "second")])["donor"] == "first"


def raw_dv(path, frames):
    """A raw NTSC DV stream laid out as DV is -- per DIF sequence a header,
    two subcode, three VAUX blocks, then nine audio among 135 video -- with
    each frame's video and other blocks filled from the (video, other) seed
    pair given for it."""
    out = bytearray()
    for video, other in frames:
        for _ in range(10):
            for j in range(150):
                kind = 0 if j == 0 else 1 if j < 3 else 2 if j < 6 else 3 if (j - 6) % 16 == 0 else 4
                fill = video if kind == 4 else other
                out += bytes([kind << 5]) + bytes([(fill + j) % 256]) * 79
    path.write_bytes(bytes(out))
    return str(path)


@pytest.fixture
def ntsc_frames(monkeypatch):
    monkeypatch.setattr(REV, "frame_bytes", lambda path: 120000)


def test_a_frame_copied_from_one_file_into_the_other_is_one_playback(tmp_path, ntsc_frames):
    # Frame 1 of the donor carries frame 1's picture with its own audio and
    # subcode, as a video-only repair leaves it: still the same picture.
    ours = raw_dv(tmp_path / "ours.dv", [(1, 50), (2, 50), (3, 50)])
    theirs = raw_dv(tmp_path / "theirs.dv", [(7, 60), (2, 61), (9, 60)])
    assert REV.copied_frames(ours, 1, theirs, 1, 1)
    assert REV.copied_frames(ours, 0, theirs, 0, 3)          # one copied frame among three is enough
    assert not REV.copied_frames(ours, 0, theirs, 0, 1)
    assert not REV.copied_frames(ours, 2, theirs, 2, 1)
    assert not REV.copied_frames(ours, 1, theirs, 5, 1)      # past the donor's end
    assert not REV.copied_frames(ours, 1, theirs, -1, 1)     # before its start


def test_a_donor_that_does_not_hold_the_moment_is_passed_over_with_why(tmp_path, ntsc_frames):
    fps = 30000 / 1001
    ours = raw_dv(tmp_path / "ours.dv", [(k, 0) for k in range(3)])
    fragment = raw_dv(tmp_path / "fragment.dv", [(k, 0) for k in range(3)])
    why = {}
    found = REV.donor_check(ours, [fragment], {"start_frame": 1, "frame_count": 1, "dv_secs": 1 / fps}, fps,
                            str(tmp_path), starts={fragment: 600.0}, notes=why)
    assert found is None
    assert why[fragment].startswith("outside fragment, which holds 00:09:59.999-")    # frame 17982, the nearest to 600 s
    assert REV.donor_absence([fragment], why) == why[fragment]


# A fragment capture: its frame 0 is the whole capture's frame 103858,
# a start the settings give in seconds to the millisecond, 0.27 ms before
# that frame's time.
WHOLE, FRAGMENT, AT, AT_SECS = 115692, 11834, 103858, 3465.395


@pytest.mark.parametrize("subject, f0, expect", [
    ("whole", AT - 1, None),
    ("whole", AT, 0),
    ("whole", AT + FRAGMENT - 1, FRAGMENT - 1),
    ("whole", AT + FRAGMENT, None),
    ("fragment", 0, AT),
    ("fragment", FRAGMENT - 1, AT + FRAGMENT - 1),
])
@pytest.mark.parametrize("pins", [True, False], ids=["pinned", "flat"])     # flat: no frame either side to pin by
def test_a_donor_holds_the_event_from_its_first_frame_to_its_last(monkeypatch, tmp_path, subject, f0, expect, pins):
    at, start, ours, theirs = (AT, AT_SECS, WHOLE, FRAGMENT) if subject == "whole" else (-AT, -AT_SECS, FRAGMENT, WHOLE)
    donor = tmp_path / "donor.dv"
    donor.write_bytes(bytes(theirs))                         # a byte a frame
    monkeypatch.setattr(REV, "frame_bytes", lambda path: 1)

    # A still scene: past the donor's first or last frame, that frame is
    # the best match, so a search there pins the event a frame out.
    def held(f):
        return min(max(f, 0), theirs - 1)

    def locate(src, t, dst, fps_, window, span=REV.LOCATE_RUN, every=6, shift=0):
        f, k = round(t * fps_), round(span * fps_)
        return (held(f + shift) / fps_, 0.99) if 0 <= f - k and f < ours else None
    monkeypatch.setattr(REV, "locate_run", locate)
    monkeypatch.setattr(REV, "place_in_donor",
                        lambda dv, f, dst, t, fps_: held(f - at) if pins and 0 <= f < ours else None)
    monkeypatch.setattr(REV, "copied_frames", lambda *a: False)
    monkeypatch.setattr(REV, "run_detector", lambda donor, out, start, dur: [])
    why = {}
    d = REV.donor_check("cap.dv", [str(donor)], {"start_frame": f0, "frame_count": 1, "dv_secs": f0 / NTSC},
                        NTSC, str(tmp_path), starts={str(donor): start}, notes=why)
    if expect is None:
        assert d is None
        assert why[str(donor)] == "outside donor, which holds 00:57:45.395-01:04:20.256 of this capture"
    else:
        assert d is not None and d["pinned"] == pins, why
        assert round(d["donor_secs"] * NTSC) == expect


def test_a_donor_with_no_reason_given_was_not_found():
    assert REV.donor_absence(["/a/one.dv", "/a/two.dv"], {"/a/one.dv": "outside one"}) \
        == "outside one; moment not found in two"


@pytest.mark.parametrize("argv, message", [
    (["--donor-start", "5"], "--donor-start follows the --donor it gives the start of"),
    (["--donor", "x.dv", "--donor-start", "nan"], "not a finite number of seconds"),
])
def test_a_donor_start_belongs_to_a_donor_and_is_a_number(argv, message):
    import subprocess
    r = subprocess.run([sys.executable, str(HERE / "build_dropout_findings.py"), "--root", "/nonexistent"] + argv,
                       capture_output=True, text=True)
    assert r.returncode == 2 and message in r.stderr


def test_an_uncertain_warning_outranks_an_uncertain_reassurance():
    # Neither settles anything, so the one that warns is the one to show.
    assert REV.donor_rank(donor(False, True)) < REV.donor_rank(donor(False, False))


def test_an_unpinned_hit_beside_the_event_still_warns():
    # Unpinned, the event's frames are good to a few either way, so a hit
    # that misses them by one says as much as one that lands on them: what
    # separates the two unpinned ranks is whether anything was found.
    nearby = donor(False, False, clean=False)
    assert REV.donor_rank(nearby) == 2
    assert REV.donor_rank(nearby) < REV.donor_rank(donor(False, False, clean=True))


def test_an_empty_unpinned_donor_does_not_hide_a_later_warning():
    picked = REV.pick_donor([donor(False, False, "empty", clean=True),
                             donor(False, False, "nearby", clean=False)])
    assert picked["donor"] == "nearby"


def test_an_unpinned_warning_is_not_displaced_by_a_later_empty_donor():
    picked = REV.pick_donor([donor(False, False, "nearby", clean=False),
                             donor(False, False, "empty", clean=True)])
    assert picked["donor"] == "nearby"


def test_a_pinned_donor_still_outranks_any_unpinned_warning():
    picked = REV.pick_donor([donor(False, False, "nearby", clean=False),
                             donor(True, True, "pinned")])
    assert picked["donor"] == "pinned"


# At the start of a tape (or after a break's flat frames) there is no run of
# pictures before the event to match: the run after it finds the moment.
def test_a_moment_at_the_start_of_a_tape_is_found_by_the_run_after_it(monkeypatch, tmp_path):
    fps, lag = NTSC, 10.844                                  # the donor runs 10.844 s later
    def locate(src, t, dst, fps_, window, span=REV.LOCATE_RUN, every=6, shift=0.0):
        return None if t < span else (t + lag, 0.99)         # a run needs `span` seconds of frames before t
    monkeypatch.setattr(REV, "locate_run", locate)
    monkeypatch.setattr(REV, "place_in_donor", lambda *a: None)
    monkeypatch.setattr(REV, "run_detector", lambda donor, out, start, dur: [])
    r = {"start_frame": 4, "frame_count": 1, "dv_secs": 4 / fps}
    d = REV.donor_check("cap.dv", ["donor.dv"], r, fps, str(tmp_path))
    assert d is not None and d["clean"]
    assert round(d["donor_secs"] * fps) == 4 + round(lag * fps)     # the event's own frame in the donor


def test_no_donor_holds_the_moment():
    assert REV.pick_donor([]) is None


def test_donors_past_a_conclusive_answer_are_not_examined():
    # Each donor costs a scan of the donor capture, so the search stops as
    # soon as nothing later could better what is in hand.
    seen = []

    def results():
        for d in (donor(False, True, "a"), donor(True, False, "b"), donor(True, False, "c")):
            seen.append(d["donor"])
            yield d
    assert REV.pick_donor(results())["donor"] == "b"
    assert seen == ["a", "b"]


# The row-band detector counts bands, not rows, so that a capture of another
# height reads the same. Turning the count back into rows is what lets a
# still mark the band for the eye that has to settle it -- and the rows
# marked have to be the rows that were measured: the detector lays its bands
# over the picture less the head-switching lines at the bottom, each band a
# whole number of lines, which leaves the last few lines in no band.
def test_a_band_becomes_the_rows_the_measurement_used():
    # 480 lines less the 8 excluded is 472: ten bands of 47.
    assert CLS.band_rows_of(0, 10, 480) == (0, 46)
    assert CLS.band_rows_of(5, 10, 480) == (235, 281)
    assert CLS.band_rows_of(9, 10, 480) == (423, 469)


def test_the_marked_rows_are_the_rows_the_detector_measured():
    # Spreading the bands over the whole height instead walks the marks down
    # the picture -- nine rows by the bottom band of a 480-line capture --
    # and points the reviewer at rows nothing was measured on.
    for height, crop in ((480, 8), (486, 8), (576, 0), (480, 0)):
        band_h = (height - crop) // 10
        for b in range(10):
            assert CLS.band_rows_of(b, 10, height, crop) == (b * band_h, (b + 1) * band_h - 1)


def test_the_bands_are_contiguous_and_inside_the_picture():
    # No row may fall between two bands or belong to both, at any height or
    # count -- a gap would put a defect's rows outside every band.
    for height in (480, 486, 576):
        for n in (4, 7, 10, 16):
            spans = [CLS.band_rows_of(b, n, height) for b in range(n)]
            assert spans[0][0] == 0
            assert spans[-1][1] <= height - 1
            for (_, end), (start, _) in zip(spans, spans[1:]):
                assert start == end + 1


def test_a_band_count_that_makes_no_sense_still_gives_rows():
    assert CLS.band_rows_of(0, 0, 480) == (0, 471)        # no bands: the measured height
    assert CLS.band_rows_of(99, 10, 480) == (423, 469)    # past the end: the last band
    assert CLS.band_rows_of(-1, 10, 480) == (0, 46)       # before the start: the first


# A row-band event is judged on the DVD by the three tests the detector
# applied on the DV: the band's frame-to-frame difference standing out from
# the frame's other bands, rising above its own recent level, and falling
# back afterwards. The whole-frame rule cannot stand in -- a band a tenth of
# the picture high barely moves the frame's mean.
def band_series(n_bands=10, frames=40, quiet=2.0, hot=None, hot_band=5, stays=False):
    """Per-band frame-difference series, optionally with one band lifted."""
    bands = [[quiet] * frames for _ in range(n_bands)]
    if hot is not None:
        for f in range(20, 24):
            bands[hot_band][f] = hot
        if stays:                      # a pan: the band is still lifted afterwards
            for f in range(24, frames):
                bands[hot_band][f] = hot * 0.8
    return bands


def test_a_band_the_dvd_shows_too_is_not_a_verdict():
    # Both transfers showing a lifted band settles nothing: they are the same
    # footage measured twice, and motion lifts it in both exactly as damage
    # would. The measurement is reported and a reviewer decides.
    verdict, detail = CLS.band_verdict(band_series(hot=40.0), 5, 18, 26, 22)
    assert verdict == "inconclusive"
    assert "40.0" in detail


def test_a_band_the_dvd_does_not_show_is_this_playbacks():
    assert CLS.band_verdict(band_series(), 5, 18, 26, 22)[0] == "DV only"


def test_a_band_that_stays_lifted_is_motion_not_a_dropout():
    # The return test: a pan keeps the band hot, so it never falls back.
    verdict, _ = CLS.band_verdict(band_series(hot=40.0, stays=True), 5, 18, 26, 22)
    assert verdict != "on DVD"


def test_a_frame_that_moves_everywhere_is_not_a_band_defect():
    # Every band lifted together: the spatial test finds nothing standing out.
    bands = band_series(quiet=2.0)
    for b in range(len(bands)):
        for f in range(20, 24):
            bands[b][f] = 40.0
    assert CLS.band_verdict(bands, 5, 18, 26, 22)[0] != "on DVD"


def test_the_band_either_side_is_searched():
    # The two transfers can sit a band apart, as they can sit a line apart:
    # a band lifted next door is still found, so the event is not dismissed
    # as absent from the DVD.
    assert CLS.band_verdict(band_series(hot=40.0, hot_band=6), 5, 18, 26, 22)[0] == "inconclusive"
    assert CLS.band_verdict(band_series(hot=40.0, hot_band=8), 5, 18, 26, 22)[0] == "DV only"


def test_a_window_that_could_not_be_read():
    assert CLS.band_verdict([], 5, 18, 26, 22)[0] == "inconclusive"
    assert CLS.band_verdict(band_series(), 5, 900, 999, 950)[0] == "inconclusive"


# The reviewer is told what they are deciding, and which files belong to the
# event, before the viewer opens: eog pages on through every other PNG in the
# folder, and those belong to other events entirely.
# Reviewing again must not ask again, install again, or file a second
# receipt: the reviewer will run this after every rebuild, and a point that
# came back for a second opinion would be answered twice and counted twice.
# The DV is 4:1:1 and the DVD 4:2:0: on the DV each field carries its own
# chroma, on the DVD the two share it. A one-field colour dropout is averaged
# away by the DVD's own encoding, so a grey measurement finding nothing says
# nothing -- and used to be reported as "DV only", a recapture candidate.
def colour_frame(rows=120, cols=64, u=128, v=128):
    import numpy as np
    f = np.zeros((3, rows, cols), dtype=np.uint8)
    f[0] = 100
    f[1] = u
    f[2] = v
    return f


def test_a_band_of_wrong_colour_departs_from_the_frame():
    f = colour_frame()
    f[1, 40:48] = 200                      # a run of rows with the wrong hue
    band, other, ratio = CLS.chroma_anomaly(f, 40, 47)
    assert band > 60 and other < 1 and ratio > CLS.DVD_CHROMA_RATIO


def test_an_evenly_coloured_picture_has_no_band():
    band, other, ratio = CLS.chroma_anomaly(colour_frame(u=200, v=90), 40, 47)
    assert band == 0.0 and ratio <= 1.0    # very blue everywhere is not damage


def test_the_measure_is_against_the_frames_own_colour():
    # The same departure in a differently graded scene reads the same.
    a, b = colour_frame(u=128), colour_frame(u=40)
    a[1, 40:48] = 128 + 70
    b[1, 40:48] = 40 + 70
    assert abs(CLS.chroma_anomaly(a, 40, 47)[2] - CLS.chroma_anomaly(b, 40, 47)[2]) < 1e-6


def test_rows_covering_the_whole_picture_do_not_divide_by_nothing():
    f = colour_frame()
    f[1, 40:48] = 200              # something to measure, so the ratio is not 0/0
    band, other, ratio = CLS.chroma_anomaly(f, 0, 119)
    assert band > 0 and other == band and ratio == 1.0


# Standing out of the frame is what a coloured object does, so the whole
# chroma verdict -- not the arithmetic alone -- has to be exercised: a band
# of wrong colour in one frame is the tape's, the same band in every frame
# is the picture. 20 of 2400 random bands of real DVD footage clear the
# level and the ratio; none clears the local contrast as well.
def colour_window(rows=120, cols=64, frames=13, hot=(), r0=40, r1=47, u=210):
    """Frames of an evenly coloured picture, `hot` of them with rows r0..r1
    the wrong hue, plus their timestamps at 29.97."""
    import numpy as np
    out = np.zeros((frames, 3, rows, cols), dtype=np.uint8)
    out[:, 0] = 100
    out[:, 1] = 128
    out[:, 2] = 128
    for f in hot:
        out[f, 1, r0:r1 + 1] = u
    return out, [round(i / 29.97, 6) for i in range(frames)]


def chroma_case(monkeypatch, hot, rows=(40, 47), search=2):
    frames, pts = colour_window(hot=hot)
    monkeypatch.setattr(CLS, "decode_colour_window", lambda *a, **k: (frames, pts))
    # The mapped moment is frame 6 of the window; d0/d1 are its DV seconds.
    return CLS.chroma_verdict("dvd.mpg", 0.0, 0.5, 0.0, 6 / 29.97, 7 / 29.97, rows, search)


def test_a_colour_band_in_one_frame_is_the_tapes(monkeypatch):
    verdict, detail = chroma_case(monkeypatch, hot=(6,))
    assert verdict == "on DVD"
    assert "band of wrong colour" in detail


def test_a_coloured_object_standing_in_those_rows_is_not_damage(monkeypatch):
    # The same band, the same level, the same ratio -- present throughout.
    verdict, detail = chroma_case(monkeypatch, hot=tuple(range(13)))
    assert verdict == "inconclusive"
    assert "4:2:0" in detail                     # and the reason is given


def test_a_colour_defect_the_dvd_does_not_show_is_not_dv_only(monkeypatch):
    verdict, detail = chroma_case(monkeypatch, hot=())
    assert verdict == "inconclusive"             # never "DV only": 4:2:0 cannot carry it
    assert "not evidence" in detail


def test_a_colour_band_outside_the_search_window_is_not_claimed(monkeypatch):
    # Frame 1 is coloured; the mapped moment is frame 6, searched +-2.
    verdict, _ = chroma_case(monkeypatch, hot=(1,))
    assert verdict == "inconclusive"


def test_a_window_too_short_to_read_is_inconclusive(monkeypatch):
    import numpy as np
    monkeypatch.setattr(CLS, "decode_colour_window",
                        lambda *a, **k: (np.zeros((1, 3, 8, 8), dtype=np.uint8), [0.0]))
    assert CLS.chroma_verdict("dvd.mpg", 0.0, 0.5, 0.0, 1.0, 1.1, (0, 3), 2)[0] == "inconclusive"


# A rebuild proposes what that run's events produced. A point proposed by an
# earlier build and not yet reviewed may not be among them -- a threshold
# moved, an event dropped out, a cluster chose another representative -- and
# publishing the new folder over the old one would take the proposal and the
# pictures it was to be judged by with it, silently.
def rebuild_proposal(tmp_path, root, archive, target, event, secs, offset, still_name, which="defect"):
    """Publish another build's proposal for the same pair: a defect anchor,
    or the `which` side of a break."""
    tape = root / f"tape_{event}"
    tape.mkdir()
    base = json.loads(archive.read_text(encoding="utf-8"))
    point = {"secs": secs, "offset": offset, "saved_at": "2026-09-22T01:00:00Z",
             "saved_by": f"classify_events_against_dvd 1.0.0 defect anchor, event #{event}"}
    staged = tape / "alignment_update.json"
    staged.write_text(json.dumps({**base, "offset_points": base["offset_points"] + [point]}),
                      encoding="utf-8")
    still = tape / still_name
    still.write_bytes(b"not a real PNG; the test viewer is stubbed")
    verdicts_path = tape / "verdicts.json"
    verdicts_path.write_text(json.dumps({
        "dv": "capture.dv", "dvd": "dvd.mpg", "alignment": str(archive), "dv_fps": 30.0,
        "alignment_points_added": [{"event": event, "which": which, "point": point,
                                    "dv_secs": secs - 1.2, "dvd_secs": secs,
                                    "offset": offset, "model": 1.0}],
        "results": [{"index": event, "stills": [still.name]}],
    }), encoding="utf-8")
    REV.publish_alignment_update(str(staged), str(target), str(archive), str(archive),
                                 str(verdicts_path))
    return point


def test_a_rebuild_keeps_a_proposal_it_no_longer_makes(tmp_path):
    root, archive, target, pending, first_still = alignment_review_fixture(tmp_path)
    fresh = rebuild_proposal(tmp_path, root, archive, target, 9, 31.4, 1.4,
                             "tape_00-00-30.000_field.png")
    review = Path(REV.review_dir_for(str(target)))
    manifest = json.loads((review / "manifest.json").read_text(encoding="utf-8"))
    points = [p["point"] for p in manifest["points"]]
    assert fresh in points, "the rebuild's own proposal is missing"
    assert pending in points, "the earlier unreviewed proposal was discarded by the rebuild"
    assert (review / first_still).is_file(), "the evidence for the carried point was discarded"
    assert (review / "tape_00-00-30.000_field.png").is_file()


def test_a_rebuild_that_proposes_the_same_point_does_not_duplicate_it(tmp_path):
    root, archive, target, pending, still_name = alignment_review_fixture(tmp_path)
    rebuild_proposal(tmp_path, root, archive, target, 7, 11.2, 1.2, still_name)
    review = Path(REV.review_dir_for(str(target)))
    manifest = json.loads((review / "manifest.json").read_text(encoding="utf-8"))
    assert len(manifest["points"]) == 1
    assert manifest["points"][0]["point"]["secs"] == 11.2


# A rebuild measures the same defect a few milliseconds away: proposed again
# so, it is the same point, and so is one a blink turned down a few
# milliseconds off -- neither is carried as a second proposal. A break's
# before and after anchors lie as close but check different scenes: one
# proposed again never retires the other.
def test_a_point_measured_again_or_turned_down_nearby_is_not_carried(tmp_path):
    for case in ("again", "declined", "other side"):
        (tmp_path / case).mkdir()
        root, archive, target, pending, _ = alignment_review_fixture(tmp_path / case)
        review = Path(REV.review_dir_for(str(target)))
        if case == "declined":
            REV.record_decline(str(target), [{"point": {"secs": pending["secs"] + 0.01,
                                                        "offset": pending["offset"] + 0.01}}], by="a blink")
            rebuild_proposal(tmp_path, root, archive, target, 9, 31.4, 1.4, "tape_9.png")
            expected = [9]
        elif case == "other side":
            rebuild_proposal(tmp_path, root, archive, target, 8, 21.0, 1.2, "tape_8.png", which="after")
            rebuild_proposal(tmp_path, root, archive, target, 9, 21.015, 1.215, "tape_9.png", which="before")
            expected = [9, 8, 7]                                   # the pending after-anchor kept
        else:
            rebuild_proposal(tmp_path, root, archive, target, 8, pending["secs"] + 0.015,
                             pending["offset"] + 0.015, "tape_8.png")
            expected = [8]
        manifest = json.loads((review / "manifest.json").read_text(encoding="utf-8"))
        assert [p["event"] for p in manifest["points"]] == expected, case


# A time-base error moves a run of lines sideways while the field disparity
# every other rule measures stays ordinary, so nothing else here would see
# it. The series records each band's displacement from the frame before;
# what a later rule would look for is one band disagreeing with the rest of
# its own frame, so a pan -- which moves them all alike -- must read alike.
def shift_frame(seed=7, rows=480, cols=720):
    import numpy as np
    rng = np.random.default_rng(seed)
    return np.cumsum(rng.integers(0, 255, (rows, cols)).astype(float), axis=1) % 255


def test_a_band_moved_sideways_is_measured_and_the_others_are_not():
    import numpy as np
    prev = shift_frame()
    cur = prev.copy()
    cur[240:288] = np.roll(prev[240:288], 3, axis=1)
    assert CLS.dd.band_shifts(prev, cur, 10) == [0.0] * 5 + [3.0] + [0.0] * 4


def test_the_whole_picture_moving_reads_alike_in_every_band():
    import numpy as np
    prev = shift_frame()
    assert CLS.dd.band_shifts(prev, np.roll(prev, -2, axis=1), 10) == [-2.0] * 10


def test_new_material_at_the_edge_does_not_decide_the_match():
    # The comparison is over the columns every candidate shift has in common,
    # so what enters at the margin as the picture moves cannot be matched to
    # what left at the other side.
    import numpy as np
    prev = shift_frame()
    cur = np.roll(prev, 4, axis=1)
    cur[:, :4] = 0.0                      # the wrapped tail replaced by new material
    assert CLS.dd.band_shifts(prev, cur, 10) == [4.0] * 10


def test_a_picture_too_narrow_to_search_reports_no_displacement():
    import numpy as np
    narrow = np.zeros((40, 16))
    assert CLS.dd.band_shifts(narrow, narrow, 4) == [0.0] * 4


# Event numbers belong to the build that made them: a rebuild numbers its own
# events, so a carried proposal and a fresh one can arrive under the same
# number while being different moments, and their stills under the same name
# while being different pictures. One answer must not cover both.
def test_a_carried_still_is_not_replaced_by_a_different_picture(tmp_path):
    root, archive, target, _, still_name = alignment_review_fixture(tmp_path)
    review = Path(REV.review_dir_for(str(target)))
    carried_bytes = (review / still_name).read_bytes()
    tape = root / "tape_9"
    tape.mkdir()
    (tape / still_name).write_bytes(b"a different picture entirely")
    base = json.loads(archive.read_text(encoding="utf-8"))
    point = {"secs": 31.4, "offset": 1.4}
    (tape / "alignment_update.json").write_text(
        json.dumps({**base, "offset_points": base["offset_points"] + [point]}), encoding="utf-8")
    (tape / "verdicts.json").write_text(json.dumps({
        "dv": "capture.dv", "dvd": "dvd.mpg", "alignment": str(archive), "dv_fps": 30.0,
        "alignment_points_added": [{"event": 9, "which": "defect", "point": point,
                                    "dv_secs": 30.0, "dvd_secs": 31.4, "offset": 1.4, "model": 1.0}],
        "results": [{"index": 9, "stills": [still_name]}],
    }), encoding="utf-8")
    REV.publish_alignment_update(str(tape / "alignment_update.json"), str(target), str(archive),
                                 str(archive), str(tape / "verdicts.json"))
    manifest = json.loads((review / "manifest.json").read_text(encoding="utf-8"))
    by_event = {p["event"]: p for p in manifest["points"]}
    assert (review / by_event[7]["stills"][0]).read_bytes() == carried_bytes
    assert (review / by_event[9]["stills"][0]).read_bytes() == b"a different picture entirely"


# The working alignment sits at the path an older tool used for its
# all-in-one updates, which merged anchors nobody reviewed straight into it.
# A build must not measure against such a file merely because it is there.
def legacy_pair(tmp_path, extra):
    root = tmp_path / "review"
    (root / "alignment").mkdir(parents=True)
    pair = tmp_path / "pair.annotations"
    pair.mkdir()
    archive = pair / "alignment.json"
    base = {"left_file": "dvd.mpg", "right_file": "capture.dv",
            "offset_points": [{"secs": 1.0, "offset": 1.0}]}
    archive.write_text(json.dumps(base), encoding="utf-8")
    working = root / "alignment" / "pair.alignment.json"
    working.write_text(json.dumps({**base, "offset_points": base["offset_points"] + extra}),
                       encoding="utf-8")
    return root, archive, working


def test_an_unreviewed_point_keeps_the_build_on_the_archive(tmp_path):
    root, archive, working = legacy_pair(tmp_path, [{"secs": 9.0, "offset": 1.3,
                                                     "saved_by": "blink merge"}])
    use, pending = REV.alignment_to_build_against(str(root), str(archive))
    assert use == str(archive.resolve()) and len(pending) == 1


def test_a_reviewed_working_alignment_is_what_the_build_uses(tmp_path):
    root, archive, working = legacy_pair(tmp_path, [{"secs": 9.0, "offset": 1.3,
                                                     "reviewed_at": "2026-09-22T00:00:00Z"}])
    use, pending = REV.alignment_to_build_against(str(root), str(archive))
    assert use == str(working) and pending == []


def test_a_working_copy_of_the_archive_is_usable(tmp_path):
    # Published before any point is accepted: same points, no review stamps.
    root, archive, _ = legacy_pair(tmp_path, [])
    use, pending = REV.alignment_to_build_against(str(root), str(archive))
    assert use.endswith("alignment/pair.alignment.json") and pending == []


def test_no_working_file_means_the_archive(tmp_path):
    root, archive, working = legacy_pair(tmp_path, [])
    working.unlink()
    assert REV.alignment_to_build_against(str(root), str(archive)) == (str(archive.resolve()), [])


@pytest.mark.parametrize("broken, role", [("working", "working"), ("archive", "archive")])
def test_an_unreadable_alignment_cannot_be_treated_as_reviewed(tmp_path, broken, role):
    root, archive, working = legacy_pair(tmp_path, [])
    (working if broken == "working" else archive).write_text("not JSON", encoding="utf-8")
    with pytest.raises(ValueError, match=f"cannot verify {role} alignment"):
        REV.alignment_to_build_against(str(root), str(archive))


def test_raw_dv_frame_size_uses_the_probed_standard_when_size_is_ambiguous(monkeypatch):
    monkeypatch.setattr(DET, "probe_codec", lambda _: "dvvideo")
    monkeypatch.setattr(DET, "probe_container", lambda _: "dv")
    # 720000 bytes is five PAL frames and six NTSC frames: file size alone
    # cannot say which framing is present.
    monkeypatch.setattr(DET.os.path, "getsize", lambda _: 720000)
    assert DET.raw_dv_frame_bytes("capture.dv", 25.0) == 144000
    assert DET.raw_dv_frame_bytes("capture.dv", 30000 / 1001) == 120000
    assert DET.raw_dv_frame_bytes("capture.dv", 24.0) == 0


# A plan line cut to a fixed number of characters stops mid-word, and the
# donor sentence's last clause is the one that decides the action: "a
# candidate until the donor frames are checked by eye" became "; a".
def test_a_clipped_line_ends_on_a_word():
    long = "clean on the event's frame(s) at 00:54:04.708 by this detector; a candidate until checked"
    out = REV.clip(long, 60)
    assert out.endswith("...") and len(out) <= 60
    assert long.startswith(out[:-3])          # a prefix of the original,
    assert not out[:-3].rstrip().endswith(("a", "b"))  # not cut mid-word
    assert " " not in out[len(out.rstrip('.')) - 1:]   # nothing dangling before the mark


def test_a_line_that_fits_is_left_alone():
    assert REV.clip("donor: none", 60) == "donor: none"
    assert REV.clip("x" * 60, 60) == "x" * 60


def test_one_long_word_is_still_cut():
    # No word boundary to cut on: better a hard cut than a line that runs on.
    out = REV.clip("x" * 200, 40)
    assert len(out) == 40 and out.endswith("...")


# Where the DVD is mapped decides every DVD verdict in the plan, so a
# proposal still waiting to be blinked belongs at the top of it, not in a
# tool's help text the reviewer has no reason to read.
def plan_with_alignment_work(tmp_path, monkeypatch, proposed, legacy):
    monkeypatch.setattr(REV, "pending_alignment_points",
                        lambda root: REV.AlignmentWork(proposed, legacy))
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [])
    monkeypatch.setattr(REV, "write_recapture_plan", lambda *a, **k: None)
    REV.write_plan(str(tmp_path))
    return (tmp_path / "REVIEW_PLAN.md").read_text()


def test_the_plan_opens_with_the_proposals_to_blink_when_points_wait(tmp_path, monkeypatch):
    plan = plan_with_alignment_work(tmp_path, monkeypatch, proposed=7, legacy=0)
    assert "## Step 0 -- Blink the 7 alignment point(s) still open" in plan
    assert "blink_align.py --root" in plan and "--proposals --walk" in plan
    assert "--points --walk" not in plan.split("## Tapes")[0].split("Survey it once")[0]
    assert plan.index("Step 0") < plan.index("## Tapes")
    # What follows the blinks: a rebuild on the kept scans, not a new scan.
    assert "examples/build_hi8_dropout_findings.sh TAPE ..." in plan
    assert plan.index("--proposals --walk") < plan.index("build_hi8_dropout_findings.sh TAPE") < plan.index("## Tapes")
    assert "review-alignments" not in plan and "accept or decline" not in plan


def test_the_plan_says_nothing_of_alignment_when_nothing_waits(tmp_path, monkeypatch):
    assert "Step 0" not in plan_with_alignment_work(tmp_path, monkeypatch, proposed=0, legacy=0)


def test_the_plan_names_the_blink_mode_each_kind_of_point_needs(tmp_path, monkeypatch):
    # Two kinds, two modes: a proposal waiting in a review folder is not the
    # same as a point sitting in the working alignment with no blink behind it.
    plan = plan_with_alignment_work(tmp_path, monkeypatch, proposed=7, legacy=3)
    assert "## Step 0 -- Blink the 10 alignment point(s) still open" in plan
    assert "7 point(s) are proposals" in plan and "--proposals --walk" in plan
    assert "3 point(s) sit in a working alignment with no blink behind them" in plan
    assert plan.index("--proposals --walk") < plan.index("--points --walk")


def test_a_point_with_no_blink_alone_still_opens_the_plan(tmp_path, monkeypatch):
    plan = plan_with_alignment_work(tmp_path, monkeypatch, proposed=0, legacy=1)
    assert "## Step 0 -- Blink the 1 alignment point(s) still open" in plan
    assert "--points --walk" in plan and "--proposals --walk" not in plan
    assert "examples/build_hi8_dropout_findings.sh TAPE ..." in plan


# Declining is a decision, and has to outlive the sitting it was made in.
# Without a record, every point turned down comes back at the next review
# and at every review after it -- the same evening again, for as long as the
# tree exists. Two prompts make one answer: open the stills, then decide.
def answering(*replies):
    """An `ask` that gives these replies in turn, recording the prompts."""
    seen, it = [], iter(replies)
    def ask(prompt):
        seen.append(prompt)
        return next(it)
    ask.prompts = seen
    return ask


def viewer_ok(command):
    return SimpleNamespace(returncode=0)


# A working alignment holding points an older tool merged into it is work
# too, and a different command answers it. Counting only the proposals in
# review folders reported nothing to do for a pair whose working file the
# build guard was refusing to use.
def test_unreviewed_points_in_a_working_alignment_are_counted(tmp_path):
    root, archive, working = legacy_pair(tmp_path, [{"secs": 9.0, "offset": 1.3,
                                                     "saved_by": "blink merge"}])
    (root / "tape").mkdir()
    (root / "tape" / "verdicts.json").write_text(
        json.dumps({"alignment": str(archive)}), encoding="utf-8")
    work = REV.pending_alignment_points(str(root))
    assert (work.proposed, work.legacy, work.total) == (0, 1, 1)
    assert REV.alignment_to_build_against(str(root), str(archive))[0] == str(archive.resolve())


# The decline record is the only copy of those decisions, so it is written
# the way the alignment is -- in one step -- and a copy this tool cannot
# read is kept rather than overwritten: what it holds is a reviewer's
# evening, and losing it shows only as the questions coming back.
def test_the_decline_record_names_its_pair(tmp_path):
    update = tmp_path / "19950810_19960524_trimmed.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    REV.record_decline(str(update), [{"point": {"secs": 9.0, "offset": 1.3}, "event": 4}])
    kept = json.loads(Path(REV.declined_path(str(update))).read_text(encoding="utf-8"))
    assert kept["pair"] == "19950810_19960524_trimmed"


def test_an_unreadable_decline_record_is_kept_not_overwritten(tmp_path, capsys):
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    REV.record_decline(str(update), [{"point": {"secs": 9.0, "offset": 1.3}, "event": 4}])
    Path(REV.declined_path(str(update))).write_text("{ not json", encoding="utf-8")
    REV.record_decline(str(update), [{"point": {"secs": 11.0, "offset": 1.4}, "event": 5}])
    spoiled = list(tmp_path.glob("pair.declined.json.unreadable-*"))
    assert len(spoiled) == 1 and spoiled[0].read_text(encoding="utf-8") == "{ not json"
    assert "kept as" in capsys.readouterr().err
    kept = json.loads(Path(REV.declined_path(str(update))).read_text(encoding="utf-8"))
    assert [p["point"]["secs"] for p in kept["points"]] == [11.0]


def test_nothing_of_a_half_written_record_is_left_behind(tmp_path, monkeypatch):
    # The write fails after the temporary file exists: the record that was
    # there is untouched, and no temporary file is left to be read as one.
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    REV.record_decline(str(update), [{"point": {"secs": 9.0, "offset": 1.3}, "event": 4}])
    before = Path(REV.declined_path(str(update))).read_text(encoding="utf-8")

    def boom(*a, **k):
        raise OSError("disk full")
    monkeypatch.setattr(REV.os, "replace", boom)
    with pytest.raises(OSError):
        REV.record_decline(str(update), [{"point": {"secs": 11.0, "offset": 1.4}, "event": 5}])
    assert Path(REV.declined_path(str(update))).read_text(encoding="utf-8") == before
    assert list(tmp_path.glob(".declined.*.tmp")) == []


# Deleting an entry from the decline record is how a decline is reconsidered,
# so the file is edited by hand and can come back as anything a person can
# type -- not only as broken JSON. None of it may take out the review.
@pytest.mark.parametrize("text, why", [
    ("[]", "a list where the record is"),
    ('"nothing declined"', "a string"),
    ("42", "a number"),
    ("null", "null"),
    ('{"points": "9.0"}', "points holding a string"),
    ('{"points": [1, 2]}', "points holding numbers"),
])
def test_a_hand_edited_record_of_the_wrong_shape_is_kept_not_obeyed(tmp_path, capsys, text, why):
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    Path(REV.declined_path(str(update))).write_text(text, encoding="utf-8")

    assert REV.declined_points(str(update)) == []          # no crash, nothing obeyed
    assert "offered again" in capsys.readouterr().err, why

    REV.record_decline(str(update), [{"point": {"secs": 11.0, "offset": 1.4}, "event": 5}])
    spoiled = list(tmp_path.glob("pair.declined.json.unreadable-*"))
    assert len(spoiled) == 1 and spoiled[0].read_text(encoding="utf-8") == text
    kept = json.loads(Path(REV.declined_path(str(update))).read_text(encoding="utf-8"))
    assert [p["point"]["secs"] for p in kept["points"]] == [11.0]


@pytest.mark.parametrize("text", ['{"points": null}', '{"version": 1}'])
def test_an_emptied_record_is_read_as_empty_not_broken(tmp_path, text):
    # Deleting the last entry leaves a record with nothing in it. That is a
    # reviewer having changed their mind, not a damaged file.
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    Path(REV.declined_path(str(update))).write_text(text, encoding="utf-8")
    assert REV.declined_points(str(update)) == []
    REV.record_decline(str(update), [{"point": {"secs": 11.0, "offset": 1.4}, "event": 5}])
    assert list(tmp_path.glob("pair.declined.json.unreadable-*")) == []
    assert REV.declined_points(str(update)) == [{"secs": 11.0, "offset": 1.4}]


def test_a_point_written_without_its_wrapper_is_read(tmp_path):
    # A reviewer pasting a point in by hand writes the point, not the record
    # this tool wraps it in.
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    Path(REV.declined_path(str(update))).write_text(
        json.dumps({"points": [{"secs": 9.0, "offset": 1.3}]}), encoding="utf-8")
    assert REV.declined_points(str(update)) == [{"secs": 9.0, "offset": 1.3}]


def test_what_a_reviewer_added_to_the_record_survives(tmp_path):
    update = tmp_path / "pair.alignment.json"
    update.write_text(json.dumps({"offset_points": []}), encoding="utf-8")
    Path(REV.declined_path(str(update))).write_text(json.dumps(
        {"version": 1, "note": "checked these with blink on 23 Sep",
         "points": [{"point": {"secs": 9.0, "offset": 1.3}, "why": "different moment"}]}),
        encoding="utf-8")
    REV.record_decline(str(update), [{"point": {"secs": 11.0, "offset": 1.4}, "event": 5}])
    kept = json.loads(Path(REV.declined_path(str(update))).read_text(encoding="utf-8"))
    assert kept["note"] == "checked these with blink on 23 Sep"
    assert kept["points"][0]["why"] == "different moment"
    assert [p["point"]["secs"] for p in kept["points"]] == [9.0, 11.0]


# blink_align.py: where the accepted alignment moved, and far
# enough inside each stretch that a blink does not straddle its edge.
BLK_SPEC = importlib.util.spec_from_file_location("blink_align", HERE / "blink_align.py")
BLK = importlib.util.module_from_spec(BLK_SPEC)
BLK_SPEC.loader.exec_module(BLK)
NTSC = 30000 / 1001


def pairs_of(root):
    """The changed pairs, with the fixture's stand-in DV taken as NTSC."""
    return BLK.changed_pairs(str(root), standard=lambda path: (NTSC, 2000.0))


def model(*points):
    return {"left_file": "dvd.mpg", "right_file": "capture.dv",
            "offset_points": [{"secs": s, "offset": o} for s, o in points]}


def test_changed_regions_are_ranked_by_how_far_the_model_moved():
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (200, 0.1), (400, 0.0), (700, -0.5), (900, 0.0), (1000, 0.0))
    regions = BLK.changed_regions(old, new, 1000, NTSC)
    assert len(regions) == 2
    assert abs(regions[0].change_frames - (-0.5 * NTSC)) < 0.5     # the larger move first
    assert abs(regions[0].dv_secs - 700.5) < 1.0                         # at its peak (DV time)
    assert abs(regions[0].left_secs - (regions[0].dv_secs + regions[0].new_offset)) < 1e-9
    assert regions[1].start < 200 < regions[1].end


def test_a_change_under_the_threshold_is_no_region():
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (500, 0.02), (1000, 0.0))                       # under one frame
    assert BLK.changed_regions(old, new, 1000, NTSC) == []


def test_a_step_keeps_the_blink_inside_its_stretch():
    # A step at a recording break: the peak sits on the stretch's first
    # sample, and a blink centred there would show the scene before the break.
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (499.9, 0.0), (500.2, 0.2), (1000, 0.0))      # then ramps back
    edge = BLK.changed_regions(old, new, 1000, NTSC)[0]
    kept = BLK.changed_regions(old, new, 1000, NTSC, margin=3.0)[0]
    assert kept.dv_secs >= kept.start + 3.0 and kept.dv_secs <= kept.end - 3.0
    assert edge.dv_secs < kept.dv_secs


def test_a_blink_is_wide_enough_to_nudge_back_to_the_archive_model():
    # 44 frames apart: a 60-frame strip centred on the new model gives only
    # 30 frames of nudge, short of the old model's frame.
    region = BLK.Region(0, 100, 50, 50, 1.2, 1.2 - 44 / NTSC, NTSC)
    frames = BLK.strip_frames(region, 60)
    assert frames // 2 >= 44 + 30
    small = BLK.Region(0, 100, 50, 50, 0.1, 0.0, NTSC)
    assert BLK.strip_frames(small, 60) == 2 * (2 + 1 + 30)          # 0.1 s is 2.997 frames


# A blink is the stronger check: its Save Offset becomes an accepted point
# with its own source, and overrules a review-accepted point that it
# contradicts nearby -- but only when it moved the model.
def blink_pair(tmp_path):
    root = tmp_path / "review"
    updates = root / "alignment"
    (updates / "pair.review").mkdir(parents=True)
    (tmp_path / "pair.annotations").mkdir()
    archive = tmp_path / "pair.annotations" / "alignment.json"
    base = {"left_file": "dvd.mpg", "right_file": "capture.dv",
            "offset_points": [{"secs": 0.0, "offset": 1.0}, {"secs": 1000.0, "offset": 1.0}]}
    archive.write_text(json.dumps(base), encoding="utf-8")
    accepted = {"secs": 101.0, "offset": 1.2, "reviewed_at": "2026-09-23T10:00:00Z",
                "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #4"}
    working = updates / "pair.alignment.json"
    working.write_text(json.dumps({**base, "offset_points": base["offset_points"][:1] + [accepted]
                                   + base["offset_points"][1:]}), encoding="utf-8")
    (updates / "pair.review" / "manifest.json").write_text(
        json.dumps({"archive_alignment": str(archive), "points": []}), encoding="utf-8")
    return root, working, accepted


def blink_download(root, path, secs, offset, at="2026-09-23T20:00:00Z"):
    path.write_text(json.dumps({
        "aligned_by": "blink_compare.sh", "survey_dir": str(root / "blinks" / "s" / "capture_01"),
        "left_file": "dvd.mpg", "right_file": "capture.dv", "aligned_at_secs": secs, "offset": offset,
        "aligned_at": at, "extraction_revision": "fixed-target-preroll-v2"}), encoding="utf-8")
    return str(path)


def receipts(root):
    return sorted(str(p) for p in (root / "blinks").rglob("*_offset_*.json"))


def test_a_blink_saved_at_nudge_zero_confirms_and_overrules_nothing(tmp_path):
    root, working, accepted = blink_pair(tmp_path)
    sign = 1
    model = json.loads(working.read_text())
    dv = 105.0 - CLS.offset_for_dv(model, sign, 105.0 - 1.2)
    offset = CLS.offset_for_dv(model, sign, dv)
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + offset, 6), round(offset, 6))
    asked = []
    BLK.import_saves(str(root), [saved], pairs_of(root))
    assert asked == []
    assert any(REV.same_alignment_point(p, accepted) for p in json.loads(working.read_text())["offset_points"])


# The sizes an alignment records are those of the files a blink measured it
# on: an install records them when neither file has changed since the blink
# was saved, and leaves them alone when one has -- a blink of the file before
# its rebuild says nothing about the file after.
def test_an_installed_blink_records_the_sizes_of_the_files_it_was_made_on(tmp_path, monkeypatch):
    root, working, _ = blink_pair(tmp_path)
    monkeypatch.chdir(tmp_path)
    (tmp_path / "dvd.mpg").write_bytes(b"d" * 300)
    (tmp_path / "capture.dv").write_bytes(b"v" * 1200)
    model = json.loads(working.read_text())

    def blink_at(dv, at, name):
        offset = CLS.offset_for_dv(model, 1, dv)
        return blink_download(root, tmp_path / name, round(dv + offset, 6), round(offset, 6), at=at)
    BLK.import_saves(str(root), [blink_at(300.0, "2026-09-23T20:00:00Z", "alignment.json")], pairs_of(root))
    after = json.loads(working.read_text())
    assert len(after["offset_points"]) == 4 and "left_file_size" not in after       # the files are newer
    now = datetime.now(timezone.utc) + timedelta(minutes=1)
    BLK.import_saves(str(root), [blink_at(600.0, now.strftime("%Y-%m-%dT%H:%M:%S.000Z"), "alignment (1).json")],
                     pairs_of(root))
    after = json.loads(working.read_text())
    assert (after["left_file_size"], after["right_file_size"]) == (300, 1200)


@pytest.mark.parametrize("beside", [1.073222, 1.2])
def test_a_shifted_check_decides_the_point_it_was_placed_at_not_one_where_it_landed(tmp_path, beside):
    # The check of a point at 0 s is centred a second in; a point there is
    # another point, which this save neither confirms nor replaces.
    root, working, accepted = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    landed = {"secs": 1.174322, "offset": beside, "saved_by": "blink_compare.sh, an earlier blink",
              "reviewed_at": "2026-09-20T10:00:00Z"}
    model["offset_points"].insert(1, landed)
    working.write_text(json.dumps(model), encoding="utf-8")
    blinks = root / "blinks" / "s"
    (blinks / "capture_01").mkdir(parents=True)
    (blinks / "regions.tsv").write_text(
        BLK.REGIONS_HEADER + "tape\tpair\t1\t-1.000\t0.000\t1.000000\t1.000000\t0.00\t0.000\t0.000\tcapture_01\t\n")
    saved = blink_download(root, tmp_path / "alignment.json", 1.174322, 1.073222)
    BLK.import_saves(str(root), [saved], pairs_of(root))
    points = json.loads(working.read_text())["offset_points"]
    assert not any(p["secs"] == 0.0 for p in points)                      # the start point was checked: replaced
    assert any(p["secs"] == 1.174322 and p["offset"] == beside for p in points)   # the other is left as it was
    assert any(p["secs"] == 1.174322 and p["offset"] == 1.073222 and "capture_01" in p["saved_by"] for p in points) \
        or beside == 1.073222


def test_the_latest_save_for_a_moment_wins(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    first = blink_download(root, tmp_path / "alignment.json", 105.0, 1.1, at="2026-09-23T20:00:00Z")
    second = blink_download(root, tmp_path / "alignment (1).json", 105.0, 1.0, at="2026-09-23T20:05:00Z")
    saves, complaints = BLK.blink_saves(str(root), [first, second], pairs_of(root))
    assert complaints == [] and len(saves) == 1 and saves[0].point["offset"] == 1.0


# A declined break anchor must stay out of the model the events are judged
# with, even when the rebuild measures it a few milliseconds differently.
def test_a_declined_anchor_is_not_used_even_when_measured_again():
    fps = 30000 / 1001
    results = [anchored(7, 50.0, 51.5, 52.0, 52.5)]
    remeasured = {"secs": 51.5 + 0.044, "offset": 1.5 - 0.004}             # the 19950622 case
    out, added = CLS.alignment_with_anchors(ALIGN, +1, results, fps, declined=[remeasured])
    assert [a["which"] for a in added] == ["after"]
    assert not any(abs(p["secs"] - 51.5) < 0.01 for p in out["offset_points"])
    elsewhere = {"secs": 51.5, "offset": 1.5 + 2 / fps}                     # a different measurement
    _, added = CLS.alignment_with_anchors(ALIGN, +1, results, fps, declined=[elsewhere])
    assert [a["which"] for a in added] == ["before", "after"]


def judged_fixture(tmp_path, anchor):
    """A tape judged with a break anchor this run measured, still a proposal."""
    root, archive, target, _, _ = alignment_review_fixture(tmp_path)
    verdicts_path = root / "tape" / "verdicts.json"
    verdicts = json.loads(verdicts_path.read_text(encoding="utf-8"))
    base = json.loads(archive.read_text(encoding="utf-8"))["offset_points"]
    verdicts["alignment_points_added"] = [{"event": 3, "which": "before", "point": anchor}]
    verdicts["alignment_points_judged"] = base + [anchor]
    verdicts_path.write_text(json.dumps(verdicts), encoding="utf-8")
    return root, target


ANCHOR = {"secs": 300.0, "offset": 1.4, "saved_by": "classify_events_against_dvd 1.0.0 break anchor, event #3"}


def test_a_pending_or_accepted_break_anchor_needs_no_rebuild(tmp_path):
    root, target = judged_fixture(tmp_path, ANCHOR)
    assert REV.tapes_due_rebuild(str(root)) == []                   # pending: measured again the same way
    working = json.loads(target.read_text(encoding="utf-8"))
    working["offset_points"].append({**ANCHOR, "reviewed_at": "2026-09-23T12:00:00Z"})
    target.write_text(json.dumps(working), encoding="utf-8")
    # Accepted as measured: the build already judged with it. (A reviewed
    # copy carries review fields, so it is matched on secs and offset.)
    assert REV.tapes_due_rebuild(str(root)) == []


def test_a_declined_break_anchor_the_build_used_needs_a_rebuild(tmp_path):
    root, target = judged_fixture(tmp_path, ANCHOR)
    REV.record_decline(str(target), [{"point": {"secs": 300.03, "offset": 1.401}}])   # as reviewed, remeasured
    assert REV.tapes_due_rebuild(str(root)) == [("tape", 1)]


def test_a_short_change_between_samples_is_found_at_its_points():
    # Three frames, peaking at 500.25 s and gone by 500.4 s: a half-second
    # sampler sees 500.0 and 500.5 unchanged and misses it entirely.
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (500.0, 0.0), (500.35, 0.1), (500.4, 0.0), (1000, 0.0))
    regions = BLK.changed_regions(old, new, 1000, NTSC)
    assert len(regions) == 1
    r = regions[0]
    assert abs(r.dv_secs - 500.25) < 1e-6 and abs(r.change_frames - 0.1 * NTSC) < 1e-6
    assert 500.0 < r.start < r.dv_secs < r.end < 500.4                  # exact threshold crossings


def test_one_frame_is_the_pair_s_frame():
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (500, 0.035), (1000, 0.0))                       # 1.05 NTSC frames, 0.875 PAL
    assert len(BLK.changed_regions(old, new, 1000, NTSC)) == 1
    assert BLK.changed_regions(old, new, 1000, 25.0) == []
    assert BLK.Region(0, 1, 0, 0, 0.04, 0.0, 25.0).change_frames == pytest.approx(1.0)


@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
@pytest.mark.parametrize("target,size,rate,fps", [("ntsc-dv", "720x480", "30000/1001", 30000 / 1001),
                                                  ("pal-dv", "720x576", "25", 25.0)])
def test_the_dv_standard_is_probed_not_assumed(tmp_path, target, size, rate, fps):
    dv = tmp_path / "capture.dv"
    __import__("subprocess").run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"testsrc=size={size}:rate={rate}",
                                  "-t", "0.4", "-target", target, "-an", str(dv)], check=True)
    probed, duration = BLK.dv_standard(str(dv))
    assert probed == pytest.approx(fps, abs=0.01)
    assert duration == pytest.approx(round(0.4 * fps) / fps, abs=1e-6)


def test_a_nudge_zero_save_at_an_anchor_confirms_it(tmp_path, capsys):
    # Within 0.1 s of the accepted point and within a frame of it: a check of
    # that point, not a rival to it. Nothing is asked and nothing removed.
    root, working, accepted = blink_pair(tmp_path)
    saved = blink_download(root, tmp_path / "alignment.json", 101.05, 1.2 + 0.01)
    asked = []
    assert BLK.import_saves(str(root), [saved], pairs_of(root)) == 0
    points = json.loads(working.read_text())["offset_points"]
    kept = [p for p in points if REV.same_alignment_point(p, accepted)]
    assert asked == [] and len(kept) == 1 and "blink_compare by eye" in kept[0]["blink_confirmed_by"]
    assert not any(p["secs"] == 101.05 for p in points)
    assert REV.declined_points(str(working)) == []
    before = working.read_bytes()
    BLK.import_saves(str(root), receipts(root), pairs_of(root))
    assert working.read_bytes() == before and "already recorded" in capsys.readouterr().out


def test_an_exact_nudge_zero_save_records_the_confirmation_too(tmp_path):
    root, working, accepted = blink_pair(tmp_path)
    saved = blink_download(root, tmp_path / "alignment.json", accepted["secs"], accepted["offset"])
    BLK.import_saves(str(root), [saved], pairs_of(root))
    kept = [p for p in json.loads(working.read_text())["offset_points"] if REV.same_alignment_point(p, accepted)]
    assert len(kept) == 1 and "blink_confirmed_at" in kept[0]


def test_only_a_point_on_the_judged_model_needs_no_rebuild(tmp_path):
    # A knot on a straight segment leaves the model as it was. Half a frame
    # off it does not: mapped times are rounded to frames, and half a frame
    # can move a window by one.
    root, target = judged_fixture(tmp_path, ANCHOR)
    working = json.loads(target.read_text(encoding="utf-8"))
    base = working["offset_points"][:]
    # Past the anchor at 300 s the judged model holds +1.4 s.
    on_line = {"secs": 500.0 + 1.4, "offset": 1.4, "reviewed_at": "2026-09-23T12:00:00Z"}
    working["offset_points"] = base + [on_line]
    target.write_text(json.dumps(working), encoding="utf-8")
    assert REV.tapes_due_rebuild(str(root)) == []
    working["offset_points"] = base + [{**on_line, "offset": 1.4 + 0.5 / NTSC}]
    target.write_text(json.dumps(working), encoding="utf-8")
    assert REV.tapes_due_rebuild(str(root)) == [("tape", 1)]


def test_a_blink_confirmation_gives_the_point_chapter_provenance(tmp_path):
    root, working, accepted = blink_pair(tmp_path)
    saved = blink_download(root, tmp_path / "alignment.json", 101.05, 1.2 + 0.01)
    BLK.import_saves(str(root), [saved], pairs_of(root))
    kept = [p for p in json.loads(working.read_text())["offset_points"] if REV.same_alignment_point(p, accepted)]
    assert kept[0]["extraction_revision"] == "fixed-target-preroll-v2"
    assert kept[0]["offset"] == accepted["offset"]                      # its measurement is kept


def test_a_nudge_zero_blink_between_points_asks_for_no_rebuild(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 400.0
    offset = CLS.offset_for_dv(model, +1, dv)
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + offset, 6), round(offset, 6))
    BLK.import_saves(str(root), [saved], pairs_of(root))
    out = capsys.readouterr().out
    assert "which it leaves unchanged" in out
    after = json.loads(working.read_text())
    placed = [p for p in after["offset_points"] if "blink_confirmed_offset" in p]
    assert len(placed) == 1
    # Stored on the model's line: the model is the same everywhere.
    for t in (0.0, 50.0, 99.0, dv, 700.0):
        assert CLS.offset_for_dv(after, +1, t) == pytest.approx(CLS.offset_for_dv(model, +1, t), abs=1e-12)


def test_a_blink_saved_a_frame_off_the_model_moves_it(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 400.0
    offset = CLS.offset_for_dv(model, +1, dv) + 1 / NTSC                  # nudged one frame
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + offset, 3), round(offset, 6))
    BLK.import_saves(str(root), [saved], pairs_of(root))
    out = capsys.readouterr().out
    assert "build_hi8_dropout_findings.sh" in out
    assert any(p["offset"] == round(offset, 6) for p in json.loads(working.read_text())["offset_points"])


def test_a_verdict_resting_on_a_declined_match_makes_its_tape_due(tmp_path):
    root, target = judged_fixture(tmp_path, ANCHOR)
    verdicts_path = root / "tape" / "verdicts.json"
    verdicts = json.loads(verdicts_path.read_text(encoding="utf-8"))
    # DV 178.979 s mapped to DVD 180.995 s; matched 6 frames early.
    verdicts["results"].append({"index": 9, "verdict": "on DVD", "dv_secs": 178.979, "dvd_secs": 180.995,
                                "match": {"offset_frames": -6}})
    verdicts_path.write_text(json.dumps(verdicts), encoding="utf-8")
    assert REV.tapes_due_rebuild(str(root)) == []
    REV.record_decline(str(target), [{"point": {"secs": 180.795, "offset": 1.816}}])
    assert REV.tapes_due_rebuild(str(root)) == [("tape", 1)]


def test_an_unreadable_decline_record_stops_a_build(tmp_path):
    # The review can offer the points again; a build must not judge as if
    # nothing had been declined.
    bad = tmp_path / "pair.declined.json"
    for text, complaint in [("{", "Expecting"), ("[]", "is an object"), ('{"points": "x"}', "list of objects"),
                            ('{"points": [{"point": {"secs": "later", "offset": 1}}]}', "entry 1"),
                            ('{"points": [{"point": {"secs": 1.0}}]}', "entry 1")]:
        bad.write_text(text, encoding="utf-8")
        record, why = CLS.load_declined(str(bad))
        assert record is None and complaint in why
    bad.write_text('{"points": [{"point": {"secs": 1.0, "offset": 0.5}}]}', encoding="utf-8")
    assert CLS.load_declined(str(bad)) == ({"points": [{"point": {"secs": 1.0, "offset": 0.5}}]}, "")
    assert CLS.load_declined(str(tmp_path / "missing.json")) == (None, "")
    events = tmp_path / "events.json"
    events.write_text('{"events": []}', encoding="utf-8")
    alignment = tmp_path / "alignment.json"
    alignment.write_text('{"left_file": "a.mpg", "right_file": "b.dv", "offset": 0}', encoding="utf-8")
    bad.write_text("[]", encoding="utf-8")
    r = __import__("subprocess").run([sys.executable, str(HERE / "judge_dropouts.py"),
                                      "--events", str(events), "--alignment", str(alignment),
                                      "--declined", str(bad)], capture_output=True, text=True)
    assert r.returncode != 0 and "cannot judge without the reviewer's declines" in r.stderr


def test_a_readable_decline_record_leaves_the_run_going(tmp_path):
    # The events record and the decline record are separate: reading one
    # must not replace the other. The run gets as far as the DV it names.
    events = tmp_path / "events.json"
    events.write_text('{"input": "nowhere.dv", "events": []}', encoding="utf-8")
    alignment = tmp_path / "alignment.json"
    alignment.write_text('{"left_file": "a.mpg", "right_file": "b.dv", "offset": 0}', encoding="utf-8")
    for name, text in [("missing.json", None), ("declined.json", '{"points": [{"point": {"secs": 1.0, "offset": 0.5}}]}')]:
        path = tmp_path / name
        if text is not None:
            path.write_text(text, encoding="utf-8")
        r = __import__("subprocess").run([sys.executable, str(HERE / "judge_dropouts.py"),
                                          "--events", str(events), "--alignment", str(alignment),
                                          "--declined", str(path)], capture_output=True, text=True)
        assert "Traceback" not in r.stderr and "DV file not found: nowhere.dv" in r.stdout + r.stderr


def test_earlier_saves_of_a_moment_are_kept_as_superseded(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    first = blink_download(root, tmp_path / "alignment.json", 105.0, 1.1, at="2026-09-23T20:00:00Z")
    second = blink_download(root, tmp_path / "alignment (1).json", 105.0, 1.0, at="2026-09-23T20:05:00Z")
    BLK.import_saves(str(root), [first, second], pairs_of(root))
    names = sorted(os.path.basename(p) for p in receipts(root))
    assert names == ["saved_offset_2026-09-23T20-05-00Z.json", "superseded_offset_2026-09-23T20-05-00Z.json"]
    assert not os.path.exists(first) and not os.path.exists(second)


def test_a_nudge_zero_install_is_not_confirmed_again_on_reimport(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 400.0
    offset = CLS.offset_for_dv(model, +1, dv)
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + offset, 3), round(offset, 6))
    BLK.import_saves(str(root), [saved], pairs_of(root))
    before = working.read_bytes()
    capsys.readouterr()
    BLK.import_saves(str(root), receipts(root), pairs_of(root))
    out = capsys.readouterr().out
    assert working.read_bytes() == before
    assert "Already installed" in out or "already recorded" in out


def test_a_blink_stays_clear_of_a_step_inside_its_stretch():
    # A splice at DV 74-75 s steps the new model by 1.5 s; the change from the
    # archive runs from there to 1000 s, 44 frames at its peak by the step.
    old = model((0, -0.3), (1000, -0.3))
    new = model((0, -0.3), (73.5, -0.35), (76.1, 1.15), (1000, 1.15))
    r = BLK.changed_regions(old, new, 1000, NTSC, frames=60)[0]
    half = r.frames / NTSC / 2
    step_end = 76.1 - 1.15                                     # the step's far end on the DV timeline
    assert r.dv_secs - half >= step_end + 1.0 - 1e-6           # the whole strip, and a second, past it
    assert r.frames == 2 * (int(1.45 * NTSC) + 1 + 30) and r.note == ""   # 43.5 frames of change


def test_a_short_gap_narrows_the_strip_and_says_so():
    old = model((0, 0.0), (1000, 0.0))
    # 40 frames of change held for 3.2 s of DV (500.2-503.4) between two
    # steps. A point's secs is the DVD's time: the DV's plus the offset.
    new = model((0, 0.0), (500.0, 0.0), (500.2 + 1.334, 1.334), (503.4 + 1.334, 1.334), (503.6, 0.0), (1000, 0.0))
    r = BLK.changed_regions(old, new, 1000, NTSC, frames=60)[0]
    half = r.frames / NTSC / 2
    assert "narrowed" in r.note and r.frames < 2 * (40 + 1 + 30)
    assert 500.2 < r.dv_secs - half and r.dv_secs + half < 503.4          # clear of both steps


def test_a_one_frame_nudge_at_an_anchor_replaces_it(tmp_path):
    # A save one frame from the point it sits on is a correction of that
    # point, however the offsets happen to round -- here exactly 1/fps.
    root, working, accepted = blink_pair(tmp_path)
    saved = blink_download(root, tmp_path / "alignment.json", accepted["secs"], accepted["offset"] + 1 / NTSC)
    BLK.import_saves(str(root), [saved], pairs_of(root))
    points = json.loads(working.read_text())["offset_points"]
    assert not any(REV.same_alignment_point(p, accepted) for p in points)
    assert any(abs(p["offset"] - (accepted["offset"] + 1 / NTSC)) < 1e-6 and "blink_compare.sh" in p["saved_by"]
               for p in points)
    assert any(REV.same_alignment_point(p, accepted) for p in REV.declined_points(str(working)))


def test_times_are_read_as_given():
    assert BLK.parse_time("75.5") == 75.5
    assert BLK.parse_time("1:14.2") == pytest.approx(74.2)
    assert BLK.parse_time("01:09:37.974") == pytest.approx(4177.974)
    for bad in ("", "1::2", "-3", "a:b", "1:2:3:4", "nan"):
        with pytest.raises(ValueError):
            BLK.parse_time(bad)


def spliced_pair():
    old = model((0, -0.3), (5000, -0.3))
    anchor_before = {"secs": 73.5, "offset": -0.35, "saved_by": "classify_events_against_dvd 1.0.0 break anchor, event #3",
                     "reviewed_at": "2026-09-23T10:00:00Z"}
    anchor_after = {"secs": 76.1, "offset": 1.15, "saved_by": "classify_events_against_dvd 1.0.0 break anchor, event #3",
                    "reviewed_at": "2026-09-23T10:00:00Z"}
    new = {**old, "offset_points": old["offset_points"][:1] + [anchor_before, anchor_after]
           + [{"secs": 5000, "offset": 1.15}]}
    return BLK.Pair("pair", "tape", "w.json", "a.json", old, new, NTSC, 5000.0)


def test_each_accepted_break_anchor_is_blinked_at_its_own_moment():
    spots = BLK.anchor_spots(spliced_pair(), 30)
    assert [round(r.dv_secs, 2) for r in spots] == [73.85, 74.95]
    assert [r.left_secs for r in spots] == [73.5, 76.1]                  # the anchor's own time and offset
    assert [r.new_offset for r in spots] == [-0.35, 1.15]
    assert "before a break" in spots[0].note and "after a break" in spots[1].note
    assert all(r.frames == 30 for r in spots)


def test_a_chosen_moment_says_when_its_strip_reaches_a_break():
    pair = spliced_pair()
    near = BLK.spot(pair, 74.2, 60)
    assert "reaches the break or splice" in near.note
    clear = BLK.spot(pair, 80.0, 60)
    assert clear.note == "" and clear.new_offset == pytest.approx(1.15)
    assert clear.left_secs == pytest.approx(80.0 + 1.15)


def test_the_index_opens_in_the_browser_only_on_a_desktop(monkeypatch):
    launched = []
    fake = lambda cmd, **kw: launched.append((cmd, kw))
    monkeypatch.setattr(BLK.shutil, "which", lambda name: "/usr/bin/xdg-open")
    monkeypatch.delenv("WAYLAND_DISPLAY", raising=False)
    monkeypatch.setenv("DISPLAY", ":0")
    assert BLK.open_in_browser("/x/index.html", popen=fake)
    assert launched[0][0] == ["xdg-open", "/x/index.html"] and launched[0][1]["start_new_session"]
    monkeypatch.delenv("DISPLAY")
    assert not BLK.open_in_browser("/x/index.html", popen=fake) and len(launched) == 1


def test_the_index_page_gives_the_whole_install_command(tmp_path):
    pair = spliced_pair()
    region = BLK.spot(pair, 80.0, 60)
    index = BLK.write_index(str(tmp_path), [(pair, 1, region, "tape_at_01")], 1.0, chosen=True,
                            root="/data/review tree")
    page = open(index, encoding="utf-8").read()
    assert f"cd {REV.REPO}" in page
    assert "capture/QualityChecks/Dropouts/blink_align.py --root &#x27;/data/review tree&#x27; --install" in page


def test_a_nudge_is_measured_from_the_offset_the_blink_was_made_with(tmp_path):
    # An anchor blink saved one frame from the anchor, just before it, on the
    # steep ramp into it: the model there is within half a frame of the save,
    # but the blink was centred on the anchor, and the save is a correction.
    root, working, accepted = blink_pair(tmp_path)
    doc = json.loads(working.read_text())
    doc["offset_points"].append({"secs": 99.0, "offset": 2.0, "reviewed_at": "2026-09-23T10:00:00Z"})
    doc["offset_points"].sort(key=lambda p: p["secs"])
    working.write_text(json.dumps(doc), encoding="utf-8")
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
                                     "change_frames\tstretch_start\tstretch_end\tblink\n"
                                     "capture\tpair\t1\t99.8\t101.0\t1.2\t1.0\t6.0\t99.8\t99.8\tcapture_01\n")
    saved_offset = round(1.2 + 1 / NTSC, 6)
    saved = blink_download(root, tmp_path / "alignment.json", round(99.7 + saved_offset, 3), saved_offset)
    BLK.import_saves(str(root), [saved], pairs_of(root))
    points = json.loads(working.read_text())["offset_points"]
    mine = [p for p in points if "blink_compare.sh" in p.get("saved_by", "")]
    assert len(mine) == 1 and mine[0]["offset"] == saved_offset and "blink_confirmed_at" not in mine[0]
    assert not any(REV.same_alignment_point(p, accepted) for p in points)


def test_a_nudge_zero_save_on_a_blink_shown_off_the_model_corrects_it(tmp_path, capsys):
    # A proposal is blinked at its own offset, three frames from the model:
    # saved at nudge 0, the blink says the proposal is right. It is installed
    # as read, not put on the model's line, and the tape is due a rebuild.
    root, working, accepted = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 500.0
    proposed = round(CLS.offset_for_dv(model, +1, dv) + 3 / NTSC, 6)
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
                                     "change_frames\tstretch_start\tstretch_end\tblink\n"
                                     f"capture\tpair\t1\t{dv}\t{dv + proposed}\t{proposed}\t1.0\t0.0\t{dv}\t{dv}"
                                     "\tcapture_01\n")
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + proposed, 3), proposed)
    (pair,) = pairs_of(root)
    (save,), _ = BLK.blink_saves(str(root), [saved], [pair])
    assert not BLK.nudged(save, model) and BLK.corrects(save, model)        # at nudge 0, yet off the model
    BLK.import_saves(str(root), [saved], pairs_of(root))
    mine = [p for p in json.loads(working.read_text())["offset_points"] if "blink_compare.sh" in p.get("saved_by", "")]
    assert len(mine) == 1 and mine[0]["offset"] == proposed and "blink_confirmed_at" not in mine[0]
    out = capsys.readouterr().out
    assert "agrees with the model" not in out and "change the alignment of" in out


def test_a_nudge_zero_save_less_than_a_frame_off_the_model_agrees_with_it(tmp_path, capsys):
    # A blink's time base and a nudge's rounding put a nudge-0 save up to
    # about 0.7 frame from a model that is right: it confirms the model.
    root, working, accepted = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 500.0
    at_model = CLS.offset_for_dv(model, +1, dv)
    shown = round(at_model + 0.7 / NTSC, 6)
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
                                     "change_frames\tstretch_start\tstretch_end\tblink\n"
                                     f"capture\tpair\t1\t{dv}\t{dv + shown}\t{shown}\t1.0\t0.0\t{dv}\t{dv}"
                                     "\tcapture_01\n")
    saved = blink_download(root, tmp_path / "alignment.json", round(dv + shown, 3), shown)
    (pair,) = pairs_of(root)
    (save,), _ = BLK.blink_saves(str(root), [saved], [pair])
    assert not BLK.corrects(save, model)
    BLK.import_saves(str(root), [saved], pairs_of(root))
    (mine,) = [p for p in json.loads(working.read_text())["offset_points"] if "blink_compare.sh" in p.get("saved_by", "")]
    assert mine["offset"] == pytest.approx(at_model) and mine["blink_confirmed_offset"] == shown
    out = capsys.readouterr().out
    assert "agrees with the model" in out and "change the alignment of" not in out
    # Installed again from a copy of its save: nothing changes, and nothing is due a rebuild.
    before = working.read_text()
    copy = tmp_path / "replay.json"
    copy.write_bytes(pathlib.Path(BLK.keep_receipt(save._replace(path=saved))[0]
                                  if os.path.exists(saved) else
                                  next((root / "blinks" / "s" / "capture_01").glob("saved_offset_*.json"))).read_bytes())
    BLK.import_saves(str(root), [str(copy)], pairs_of(root))
    out = capsys.readouterr().out
    assert working.read_text() == before and "Already installed" in out and "change the alignment of" not in out


@pytest.mark.parametrize("together", [False, True])
def test_replaying_a_save_replaces_the_confirmation_it_was_wrongly_installed_as(tmp_path, capsys, together):
    # Two proposal blinks of one moment, each saved at nudge 0 at the
    # proposal's offset, were once both stored on the model's line, their
    # readings kept beside: wrong by 2.6 frames, and neither settled.
    # Replaying the saves puts the reading in their place, once.
    root, working, accepted = blink_pair(tmp_path)
    model = json.loads(working.read_text())
    dv = 500.0
    at_model = CLS.offset_for_dv(model, +1, dv)
    proposed = round(at_model + 2.6 / NTSC, 6)
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    header = ("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
              "change_frames\tstretch_start\tstretch_end\tblink\n")
    (run / "regions.tsv").write_text(header + "".join(
        f"capture\tpair\t{n}\t{dv}\t{dv + proposed}\t{proposed}\t1.0\t0.0\t{dv}\t{dv}\tcapture_0{n}\n"
        for n in (1, 2)))
    saves = []
    for n in (1, 2):
        (run / f"capture_0{n}").mkdir()
        path = run / f"capture_0{n}" / "saved_offset_x.json"
        path.write_text(json.dumps({
            "aligned_by": "blink_compare.sh", "survey_dir": str(run / f"capture_0{n}"), "left_file": "dvd.mpg",
            "right_file": "capture.dv", "aligned_at_secs": round(dv + proposed, 3), "offset": proposed,
            "aligned_at": f"2026-10-26T16:0{n}:00Z", "extraction_revision": "fixed-target-preroll-v2"}))
        saves.append(path)
    wrong = [{"secs": dv + at_model, "offset": at_model, "saved_by": f"blink_compare.sh, capture_0{n}",
              "saved_at": f"2026-10-26T16:0{n}:00Z", "extraction_revision": "fixed-target-preroll-v2",
              "reviewed_at": "2026-10-26T16:10:00Z", "blink_confirmed_at": "2026-10-26T16:10:00Z",
              "blink_confirmed_offset": proposed, "blink_confirmed_secs": round(dv + proposed, 3)} for n in (1, 2)]
    working.write_text(json.dumps(dict(model, offset_points=sorted(model["offset_points"] + wrong,
                                                                   key=lambda p: p["secs"]))))
    copies = []
    for path in saves:                                             # replayed from copies
        copy = tmp_path / f"replay_{path.parent.name}.json"
        copy.write_bytes(path.read_bytes())
        copies.append(copy)
    # One at a time, the later confirms what the earlier installed; in one
    # call, the later supersedes the earlier, whose wrong install goes too.
    for batch in ([copies] if together else [[c] for c in copies]):
        BLK.import_saves(str(root), [str(c) for c in batch], pairs_of(root))
    assert all(path.exists() for path in saves)                    # the kept saves stay
    points = json.loads(working.read_text())["offset_points"]
    near = [p for p in points if abs(p["secs"] - (dv + at_model)) < 1.0]
    assert len(near) == 1 and near[0]["offset"] == proposed
    assert ("blink_confirmed_at" in near[0]) == (not together)
    declined = json.loads(pathlib.Path(REV.declined_path(str(working))).read_text())
    assert {round(e["point"]["offset"], 6) for e in declined["points"]} == {round(at_model, 6)}   # by position


def test_a_save_installed_from_its_own_kept_place_stays(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    (pair,) = pairs_of(root)
    folder = root / "blinks" / "s" / "capture_01"
    folder.mkdir(parents=True)
    download = blink_download(root, tmp_path / "alignment.json", 401.1, 1.1333)
    (save,), _ = BLK.blink_saves(str(root), [download], [pair])
    (kept,) = BLK.keep_receipt(save)
    assert not os.path.exists(download) and os.path.exists(kept)
    assert BLK.keep_receipt(save._replace(path=kept)) == [kept] and os.path.exists(kept)


# Break anchors are refined at full resolution: a thumbnail cannot tell
# neighbouring frames of slow footage apart, and the DVD's blank run does not
# end where the DV's does.
def moving_frames(n, start=0, step=3, h=48, w=72):
    """Frames of a slowly panning texture: frame k is the texture moved k*step pixels."""
    rng = np.random.default_rng(5)
    base = (rng.random((h, w * 4)) * 200 + 20).astype(np.uint8)
    base = np.repeat(np.repeat(base, 2, axis=0), 2, axis=1)[:h, :w * 4]
    return np.stack([base[:, (start + k) * step:(start + k) * step + w] for k in range(n)])


def test_picture_distance_forgives_level_and_a_pixel_but_not_a_frame():
    f = moving_frames(3)
    assert CLS.picture_distance(f[0], f[0] * 0.8 + 10) < 0.5                  # another transfer's levels
    shifted = np.roll(f[0], 1, axis=1)
    assert CLS.picture_distance(f[0], shifted) < CLS.picture_distance(f[0], f[1]) / 3


def test_the_anchor_is_the_candidate_whose_pictures_match(monkeypatch):
    # The DV's first good frames after a break are frames 10-12 of the pan;
    # the DVD's index j shows pan frame j + 2, so frame 10 is DVD index 8.
    pan = moving_frames(30)
    monkeypatch.setattr(CLS, "FULL", (72, 48))
    monkeypatch.setattr(CLS, "dv_thumbnails", lambda dv, first, count, size=None: pan[first:first + count].reshape(count, -1).astype(float))
    monkeypatch.setattr(CLS, "dvd_thumbnails", lambda dvd, start, count, t0, fps, size=None:
                        pan[round(start * fps) + 2:round(start * fps) + 2 + count].reshape(count, -1).astype(float))
    chosen, why = CLS.refine_anchor("dv", "dvd", 10, "after", list(range(5, 12)), 0.0, 0.0, NTSC)
    assert chosen == 8 and why.startswith("full resolution")
    chosen, _ = CLS.refine_anchor("dv", "dvd", 12, "before", list(range(7, 14)), 0.0, 0.0, NTSC)
    assert chosen == 10


def test_a_static_scene_leaves_the_anchor_to_the_edge(monkeypatch):
    still = np.repeat(moving_frames(1), 30, axis=0)
    monkeypatch.setattr(CLS, "FULL", (72, 48))
    monkeypatch.setattr(CLS, "dv_thumbnails", lambda dv, first, count, size=None: still[:count].reshape(count, -1).astype(float))
    monkeypatch.setattr(CLS, "dvd_thumbnails", lambda dvd, start, count, t0, fps, size=None: still[:count].reshape(count, -1).astype(float))
    chosen, why = CLS.refine_anchor("dv", "dvd", 10, "after", list(range(5, 12)), 0.0, 0.0, NTSC)
    assert chosen is None and "no clear match" in why


# REVIEW_PLAN.md is read tape by tape: every event of a tape in the order it
# occurs, whatever its action, and a decision made when the plan was filed by
# step carries over.
def plan_row(tape, time, frame, action, **kw):
    row = {"tape": tape, "dv_time": time, "dv_frame": str(frame), "index": str(frame), "type": "line",
           "rows": "10-12", "frames": "1", "stills": f"{tape}_{time.replace(':', '-')}_line.png",
           "source": "full scan", "action": action, "verdict": "on DVD", "donor": "", "field": "even",
           "severity": "5", "sev": 5, "review": ""}
    row.update(kw)
    return row


def test_the_plan_lists_each_tape_s_events_in_order_with_old_decisions_kept(tmp_path, monkeypatch):
    rows = [plan_row("hi8_b", "00:20:00.000", 35964, "repair"),
            plan_row("hi8_a", "00:30:00.000", 53946, "minor"),
            plan_row("hi8_a", "00:10:00.000", 17982, "recapture", verdict="DV only"),
            plan_row("hi8_a", "00:20:00.000", 35964, "inspect", verdict="inconclusive")]
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    monkeypatch.setattr(REV, "write_recapture_plan", lambda *a, **k: None)
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0))
    # The plan as it was filed by step, with the inspect item decided.
    (tmp_path / "REVIEW_PLAN.md").write_text(
        "## Step 4 -- The ones the classifier could not decide  (INSPECT stills)\n\n"
        "- a  00:20:00.000  line rows 10-12 (1 frame(s)) -- [frames](hi8_a/x.png)\n"
        "  - found by: full scan\n"
        "  - decide: [ ] recapture  [x] repair  [ ] ignore\n"
        "  - note: the DVD has it a frame later\n", encoding="utf-8")
    REV.write_plan(str(tmp_path))
    plan = (tmp_path / "REVIEW_PLAN.md").read_text()
    a, b = (plan.index("## Tape a -- 2 propose an action, 1 propose nothing to do"),
            plan.index("## Tape b -- 1 propose an action, 0 propose nothing to do"))
    assert a < b
    section_a = plan[a:b]
    times = [section_a.index(t) for t in ("00:10:00.000", "00:20:00.000", "00:30:00.000")]
    assert times == sorted(times)                                   # in the order they occur
    assert "  - RECAPTURE -- DV only" in section_a and "  - MINOR -- nothing to do proposed" in section_a
    minor = section_a[section_a.index("00:30:00.000"):]
    assert "  - decide: [ ] recapture  [ ] repair  [ ] ignore  [ ] undecided  [ ] misaligned" in minor   # the same boxes
    inspect = section_a[section_a.index("- a  00:20:00.000"):section_a.index("- a  00:30:00.000")]
    assert "  - decide: [ ] recapture  [x] repair  [ ] ignore  [ ] undecided  [ ] misaligned" in inspect
    assert "  - note: the DVD has it a frame later" in inspect


def test_the_timeline_links_one_still_per_event_in_order(tmp_path):
    tape = tmp_path / "hi8_a"
    tape.mkdir()
    rows = [plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png;a_00-20-00.000_line_rows.png"),
            plan_row("hi8_a", "00:10:00.000", 17982, "splice", stills="a_00-10-00.000_field_rows.png;"
                     "a_00-10-00.000_field.png;a_00-10-00.000_field_donor.png"),
            plan_row("hi8_a", "00:15:00.000", 26973, "missed", stills="a_00-15-00.000_missed.png")]
    for r in rows:
        for p in r["stills"].split(";"):
            (tape / p).write_bytes(b"png")
    REV.write_findings(str(tape / "findings.tsv"), [], [{k: v for k, v in r.items() if k not in ("tape", "sev")}
                                                        for r in rows])
    first = REV.link_timeline(str(tape))
    names = sorted(os.listdir(tape / "timeline"))
    assert names == ["0001_SPLICE_a_00-10-00.000_field.png", "0002_MISSED_a_00-15-00.000_missed.png",
                     "0003_MINOR_a_00-20-00.000_line.png"]
    assert first == names[0]
    assert os.readlink(tape / "timeline" / names[0]) == os.path.join("..", "a_00-10-00.000_field.png")
    assert (tape / "timeline" / names[2]).read_bytes() == b"png"


# decide_dropouts_gui.py: the plan's items served as a page, and every change written
# back into REVIEW_PLAN.md in the lines a text editor would change.
GUI_SPEC = importlib.util.spec_from_file_location("decide_dropouts_gui", HERE / "decide_dropouts_gui.py")
GUI = importlib.util.module_from_spec(GUI_SPEC)
GUI_SPEC.loader.exec_module(GUI)


def gui_tree(tmp_path):
    root = tmp_path / "review"
    tape = root / "hi8_a"
    tape.mkdir(parents=True)
    rows = [plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png"),
            plan_row("hi8_a", "00:10:00.000", 17982, "recapture", verdict="DV only",
                     stills="a_00-10-00.000_line_rows.png;a_00-10-00.000_line.png")]
    for r in rows:
        for p in r["stills"].split(";"):
            (tape / p).write_bytes(b"\x89PNG fake")
    REV.write_findings(str(tape / "findings.tsv"), [], [{k: v for k, v in r.items() if k not in ("tape", "sev")}
                                                        for r in rows])
    REV.write_plan(str(root))
    return root


def test_the_page_lists_the_events_in_order_with_their_boxes(tmp_path):
    root = gui_tree(tmp_path)
    got = GUI.items(str(root))
    assert [i["time"] for i in got] == ["00:10:00.000", "00:20:00.000"]
    first = got[0]
    assert first["key"] == "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    assert first["boxes"] == ["recapture", "repair", "ignore", "undecided", "misaligned"]
    assert [s["label"] for s in first["stills"]] == ["side by side", "frames around", "rows"]
    assert first["stills"][0]["url"].startswith("/pair/")                     # the pair first, cut from the frames
    assert first["stills"][1]["url"].startswith("/frames/")                   # then its neighbours, cut from it too
    assert first["stills"][2]["url"].startswith("/rows/")                     # the rows under the banner alone
    assert got[1]["proposed"] == "ignore" and got[1]["label"].startswith("MINOR")


# A finding with a donor capture offers each view of the donor right after
# the same view of the DVD: the pair, the frames around, the magnified rows.
# A second capture is shown beside every finding, whatever its verdict; it
# decides only a DV-only recapture or minor event, the one the DVD left open.
def test_the_donor_is_shown_for_every_verdict_and_decides_only_dv_only():
    def row(action):
        return {"index": "10", "type": "line", "frames": "1", "field": "odd", "rows": "78-79", "action": action, "command": "c",
                "stills": "", "donor": ""}
    r = {"frame_count": 1, "start_frame": 38298, "dv_secs": 1277.877, "verdict": "inconclusive"}
    damaged = {"donor": "/x/hi8_a_new_trim.dv", "donor_secs": 1277.8, "pinned": True, "same_frame": True,
               "offset": -0.077, "same_events": [("line", "00:21:17.800")], "donor_events": [("line", "00:21:17.800")]}
    inspect = row("inspect")
    kind, banner, note, heading = REV.donor_outcome(inspect, r, damaged, False, "/x/cap.dv")
    assert (kind, banner, inspect["action"], inspect["command"]) == ("shown", "inspect", "inspect", "c")   # not overruled
    assert heading == "DONOR DAMAGED ON THE SAME FRAME" and "damaged on the same frame" in inspect["donor"]
    assert note.startswith("inconclusive; the other capture")
    clean = dict(damaged, same_frame=False, same_events=[], donor_events=[])
    repair = row("repair")
    kind, _, _, heading = REV.donor_outcome(repair, dict(r, verdict="on DVD"), clean, False, "/x/cap.dv")
    assert kind == "shown" and repair["action"] == "repair" and heading.startswith("DONOR CLEAN")
    # DV only: the donor decides, as before -- a clean pinned frame is a splice.
    recapture = row("recapture")
    kind, banner, _, _ = REV.donor_outcome(recapture, dict(r, verdict="DV only"), clean, True, "/x/cap.dv")
    assert (kind, banner, recapture["action"]) == ("spliced", "splice", "splice")
    assert "dv_replace_frames.sh" in recapture["command"]


def test_each_donor_view_follows_the_same_view_of_the_dvd(tmp_path):
    root = tmp_path / "review"
    tape = root / "hi8_a"
    tape.mkdir(parents=True)
    stem = "a_00-10-00.000_line"
    row = plan_row("hi8_a", "00:10:00.000", 17982, "recapture", verdict="DV only",
                   stills=";".join(f"{stem}{s}.png" for s in ("_donor_rows", "_rows", "_donor", "")))
    for p in row["stills"].split(";"):
        (tape / p).write_bytes(b"\x89PNG fake")
    REV.write_findings(str(tape / "findings.tsv"), [], [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    REV.write_plan(str(root))
    got = GUI.items(str(root))[0]["stills"]
    assert [(s["label"], s["url"].split("/")[1], s["url"].rsplit("/", 1)[1]) for s in got] == [
        ("side by side", "pair", f"{stem}.png"), ("donor side by side", "pair", f"{stem}_donor.png"),
        ("frames around", "frames", f"{stem}.png"), ("donor frames around", "frames", f"{stem}_donor.png"),
        ("rows", "rows", f"{stem}_rows.png"), ("donor rows", "rows", f"{stem}_donor_rows.png")]


def test_a_decision_made_on_the_page_is_written_into_the_plan(tmp_path):
    import threading, urllib.request, urllib.error
    root = gui_tree(tmp_path)
    server = GUI.serve(str(root), 0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        def post(data):
            req = urllib.request.Request(base + "/api/decide", data=json.dumps(data).encode(),
                                         headers={"Content-Type": "application/json"})
            return urllib.request.urlopen(req)
        key = "a  00:20:00.000  line rows 10-12 (1 frame(s))"
        post({"key": key, "marks": ["repair", "misaligned"], "note": "DVD row  is a frame\nlater"})
        plan = (root / "REVIEW_PLAN.md").read_text()
        at = plan.index("- " + key)
        assert "  - decide: [ ] recapture  [x] repair  [ ] ignore  [ ] undecided  [x] misaligned\n  - note: DVD row is a frame later" \
            in plan[at:]
        got = json.load(urllib.request.urlopen(base + "/api/items"))
        assert got[1]["marks"] == ["repair", "misaligned"] and got[1]["note"] == "DVD row is a frame later"
        # The same decision survives regeneration.
        REV.write_plan(str(root))
        assert "[x] misaligned" in (root / "REVIEW_PLAN.md").read_text()
        with pytest.raises(urllib.error.HTTPError) as bad:
            post({"key": key, "marks": ["splice"], "note": ""})           # not offered here
        assert bad.value.code == 400
        assert urllib.request.urlopen(base + "/still/hi8_a/a_00-20-00.000_line.png").read() == b"\x89PNG fake"
        for outside in ("/still/../../etc/passwd", "/still/hi8_a/findings.tsv"):
            with pytest.raises(urllib.error.HTTPError) as miss:
                urllib.request.urlopen(base + outside)
            assert miss.value.code == 404
    finally:
        server.shutdown()
        server.server_close()


# A splice, recapture or repair says the defect was seen and needs work. A
# rebuild that finds it a frame off, or not at all, must not take the
# decision with it: it is kept in confirmed_defects.tsv with the finding and
# its stills, and comes back on the finding that matches it or, failing that,
# under its own heading in both plans. An ignore is not kept.
def rebuild_findings(root, rows):
    tape = root / "hi8_a"
    for r in rows:
        for p in r["stills"].split(";"):
            (tape / p).write_bytes(b"\x89PNG new")
    REV.write_findings(str(tape / "findings.tsv"), [], [{k: v for k, v in r.items() if k not in ("tape", "sev")}
                                                        for r in rows])


def test_a_confirmed_defect_survives_a_rebuild_that_moves_it_or_misses_it(tmp_path):
    root = gui_tree(tmp_path)
    confirmed = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    ignored = "a  00:20:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), confirmed, ["recapture"], "both fields torn")
    GUI.save(str(root), ignored, ["ignore"], "nothing there")
    ledger = REV.read_confirmed(str(root))
    assert [(e["key"], e["marks"], e["note"]) for e in ledger] == [(confirmed, "recapture", "both fields torn")]
    kept = root / "confirmed" / "hi8_a" / "a_00-10-00.000_line.png"
    assert kept.read_bytes() == b"\x89PNG fake"            # the still it was decided on, kept outside the tape folder

    # Rebuilt a frame later and a frame longer: a different item, the same defect.
    moved = plan_row("hi8_a", "00:10:00.033", 17983, "recapture", verdict="DV only", frames="2",
                     stills="a_00-10-00.033_line.png")
    rebuild_findings(root, [moved, plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png")])
    REV.write_plan(str(root))
    plan = (root / "REVIEW_PLAN.md").read_text()
    at = plan.index("- a  00:10:00.033  line rows 10-12 (2 frame(s))")
    assert "[x] recapture" in plan[at:at + 1200] and "both fields torn" in plan[at:at + 1200]
    assert REV.CONFIRMED_HEADING not in plan

    # Rebuilt without it: the decision stays, under its own heading in both plans.
    rebuild_findings(root, [plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png")])
    REV.write_plan(str(root))
    for name in ("REVIEW_PLAN.md", "RECAPTURE_PLAN.md"):
        text = (root / name).read_text()
        section = text[text.index(REV.CONFIRMED_HEADING):]
        at = section.index("- " + confirmed)
        assert "[x] recapture" in section[at:at + 1200] and "both fields torn" in section[at:at + 1200], name
        assert "(confirmed/hi8_a/a_00-10-00.000_line.png)" in section[at:at + 1200], name
    assert ignored not in (root / "confirmed_defects.tsv").read_text()
    # And regenerating again changes nothing about it.
    REV.write_plan(str(root))
    assert [e["key"] for e in REV.read_confirmed(str(root))] == [confirmed]


def test_ignore_withdraws_a_confirmed_defect_the_build_no_longer_finds(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), key, ["repair"], "")
    rebuild_findings(root, [plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png")])
    REV.write_plan(str(root))
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("ignore",), "a fence, not a dropout"))
    REV.write_plan(str(root))
    assert REV.read_confirmed(str(root)) == []
    assert REV.CONFIRMED_HEADING not in (root / "REVIEW_PLAN.md").read_text()


def test_a_neighbour_a_frame_away_is_not_mistaken_for_a_confirmed_defect(tmp_path):
    root = gui_tree(tmp_path)
    near = plan_row("hi8_a", "00:10:00.033", 17983, "recapture", verdict="DV only", stills="a_00-10-00.033_line.png")
    rebuild_findings(root, [plan_row("hi8_a", "00:10:00.000", 17982, "recapture", verdict="DV only",
                                     stills="a_00-10-00.000_line.png"), near])
    REV.write_plan(str(root))
    GUI.save(str(root), "a  00:10:00.000  line rows 10-12 (1 frame(s))", ["repair"], "")
    GUI.save(str(root), "a  00:10:00.033  line rows 10-12 (1 frame(s))", ["ignore"], "")
    assert [e["key"] for e in REV.read_confirmed(str(root))] == ["a  00:10:00.000  line rows 10-12 (1 frame(s))"]


# The judge lists by the decisions the plans hold when it runs: a box ticked
# by hand in a plan, not yet in the ledger, reaches it; one cleared there is
# gone from it.
def test_the_judge_has_the_decisions_the_plans_hold_now(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("repair",), ""))
    assert REV.decided_events(str(root), "hi8_a") == []                  # the ledger has not seen it yet
    assert [d["marks"] for d in REV.decisions_for_judge(str(root), "hi8_a")] == ["repair"]
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision((), ""))
    assert REV.decisions_for_judge(str(root), "hi8_a") == []


# A line on the still frames of a gap on the tape -- the DV flat, and the DVD
# flat at the same moment, counted from either side -- is left out of the
# plans, and said to be. Where the DVD has a picture the DV lost the signal:
# damage, listed. A frame of picture in the DV, or a whole-frame event, is
# not set aside either.
def test_a_line_on_a_recording_gaps_still_frames_is_set_aside(tmp_path):
    gap = {"last": 17975, "first": 17990, "dv": "aXggggggggggXb", "dvd": "aXggggggggggXb"}
    line = {"type": "line", "dv_frame": "17982", "frames": "1"}
    assert REV.on_tape_gap(line, [gap])
    assert REV.on_tape_gap(line, [dict(gap, dvd="aggggggggb")])                     # the DVD a few frames shorter
    assert not REV.on_tape_gap(line, [dict(gap, dvd="aXgggbbbbbbbXb")])              # the DVD has a picture
    assert not REV.on_tape_gap(dict(line, dv_frame="17977"), [gap])                  # on a disturbed frame
    assert not REV.on_tape_gap(dict(line, type="corrupt"), [gap])
    assert not REV.on_tape_gap(dict(line, frames="20"), [gap])                       # runs past the break
    root = gui_tree(tmp_path)
    (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_last_good": 17975, "dv_first_good": 17990, "dv_between_flat": 10, "dv_map": gap["dv"], "dvd_map": gap["dvd"]}}]}))
    aside = []
    assert [r["dv_time"] for r in REV.listed_rows(str(root), set_aside=aside)] == ["00:20:00.000"]
    assert [r["dv_time"] for r in aside] == ["00:10:00.000"] and len(REV.plan_rows(str(root))) == 2
    REV.write_plan(str(root))
    assert "Set aside: 1 finding(s) on the still frames of a recording gap" in (root / "REVIEW_PLAN.md").read_text()
    (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_last_good": 17975, "dv_first_good": 17990, "dv_between_flat": 10, "dv_map": gap["dv"],
        "dvd_map": "aXgggbbbbbbbXb"}}]}))                                             # a signal lost in the DV
    assert len(REV.listed_rows(str(root))) == 2


# The plans disagreeing, the one edited last is believed -- and two written
# within one tick of the clock that stamps files show the same time: then
# REVIEW_PLAN.md, which a build writes last and decisions are made in.
def test_a_decision_typed_in_the_same_clock_tick_is_kept(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("repair",), "first"))
    REV.write_plan(str(root))
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("ignore",), "second"))
    stamp = os.path.getmtime(root / "RECAPTURE_PLAN.md")
    for plan in ("REVIEW_PLAN.md", "RECAPTURE_PLAN.md"):
        os.utime(root / plan, (stamp, stamp))
    REV.write_plan(str(root))
    assert REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key] == REV.Decision(("ignore",), "second")


# A decision typed into a plan for a finding on a gap's still frames is the
# reviewer's: writing the plans records it -- in the ledger, and as a
# confirmed defect -- before anything is left out of them, and the finding
# stays listed with it; the judge is given it too. An ignore with a note is
# kept the same way.
def test_a_decision_on_a_gap_finding_is_kept_and_shown(tmp_path):
    root = gui_tree(tmp_path)
    gap = "aXggggggggggXb"
    (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_last_good": 17975, "dv_first_good": 17990, "dv_between_flat": 10, "dv_map": gap, "dvd_map": gap}}]}))
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    for marks, note in ((("repair",), "a real line after all"), (("ignore",), "the blue screen")):
        assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(marks, note))
        REV.write_plan(str(root))
        assert REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key] == REV.Decision(marks, note)
        held = {e["key"]: (e["marks"], e["note"]) for e in REV.read_review_ledger(str(root))}
        assert held[key] == (",".join(marks), note)
        assert "Set aside" not in (root / "REVIEW_PLAN.md").read_text()
        assert [d["marks"] for d in REV.decisions_for_judge(str(root), "hi8_a")] == [",".join(marks)]
        if marks == ("repair",):
            assert [e["key"] for e in REV.read_confirmed(str(root))] == [key]


def test_a_decision_typed_into_the_plan_is_kept_before_a_rebuild(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("repair",), "fill from the other field"))
    assert REV.record_plan_decisions(str(root)) == 1        # what a rebuild does before the old folder goes
    rebuild_findings(root, [plan_row("hi8_a", "00:20:00.000", 35964, "minor", stills="a_00-20-00.000_line.png")])
    REV.write_plan(str(root))
    section = (root / "REVIEW_PLAN.md").read_text().split(REV.CONFIRMED_HEADING)[1]
    assert "- " + key in section and "[x] repair" in section and "fill from the other field" in section



# blink_align.py --repairs: every event the plan decides a splice or
# recapture for is blinked at its own moment, and what the blink shows is
# written back onto that item. A repair, made on the DV's own frame, is not
# blinked; neither is an ignore.
def test_decided_repairs_are_blinked_at_their_own_moment(tmp_path):
    root = gui_tree(tmp_path)
    GUI.save(str(root), "a  00:10:00.000  line rows 10-12 (1 frame(s))", ["recapture"], "")
    GUI.save(str(root), "a  00:20:00.000  line rows 10-12 (1 frame(s))", ["ignore"], "")
    pair = BLK.Pair("pair", "hi8_a", str(tmp_path / "w.json"), str(tmp_path / "a.json"),
                    model((0, 1.0), (5000, 1.0)), model((0, 1.0), (5000, 1.0)), NTSC, 5000.0)
    spots = BLK.decided_spots(str(root), pair, 60)
    assert [(round(r.dv_secs, 3), key) for r, key in spots] == [(600.0, "a  00:10:00.000  line rows 10-12 (1 frame(s))")]
    assert spots[0][0].note.startswith("decided recapture: line rows 10-12")
    assert spots[0][0].left_secs == pytest.approx(601.0)
    GUI.save(str(root), "a  00:20:00.000  line rows 10-12 (1 frame(s))", ["repair"], "")
    assert [key for _, key in BLK.decided_spots(str(root), pair, 60)] == ["a  00:10:00.000  line rows 10-12 (1 frame(s))"]
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "Before anything is spliced or recaptured, blink each event" in plan
    assert "A repair is made on the DV's own frame and needs no blink" in plan


def test_what_a_decided_blink_shows_is_written_on_its_item(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), key, ["recapture"], "stripe across the face")
    run = root / "blinks" / "r"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text("tape\tpair\tregion\tdv_secs\tleft_secs\tworking_offset\tarchive_offset\t"
                                     "change_frames\tstretch_start\tstretch_end\tblink\titem\n"
                                     f"hi8_a\tpair\t1\t600\t601\t1.0\t1.0\t0\t600\t600\thi8_a_decided_01\t{key}\n")
    pair = BLK.Pair("pair", "hi8_a", "w", "a", {}, {}, NTSC, 5000.0)
    survey = str(run / "hi8_a_decided_01")

    def saved(offset):
        return BLK.Save("x.json", pair, {"secs": 601.0, "offset": offset}, 600.0, "2026-09-26T12:00:00Z",
                        survey, (), BLK.blink_centre(survey))
    BLK.record_on_plan(saved(1.0))                                # nudge 0: the frame is right
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "  - decide: [x] recapture  [ ] repair  [ ] ignore  [ ] undecided  [ ] misaligned\n" \
           "  - note: stripe across the face. blink 2026-09-26: the DVD frame is the right one." in plan
    # The reviewer's note ends in a full stop before the blink's own sentence.
    BLK.record_on_plan(saved(1.0 + 2 / NTSC))                     # nudged two frames
    BLK.record_on_plan(saved(1.0 + 2 / NTSC))                     # imported again: said once
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "  - decide: [x] recapture  [ ] repair  [ ] ignore  [ ] undecided  [x] misaligned\n" in plan
    assert plan.count("the DVD frame was +2 frame(s) off; the alignment is corrected") == 1
    # Blinked again after the correction, at nudge 0: settled, no longer misaligned.
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER.replace("\n", "") + "\n"
                                     f"hi8_a\tpair\t1\t600\t601\t{1.0 + 2 / NTSC}\t1.0\t2\t600\t600\t"
                                     f"hi8_a_decided_01\t{key}\n")
    BLK.record_on_plan(saved(1.0 + 2 / NTSC)._replace(saved_at="2026-09-27T09:00:00Z",
                                                        centre=BLK.blink_centre(survey)))
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "  - decide: [x] recapture  [ ] repair  [ ] ignore  [ ] undecided  [ ] misaligned\n" in plan
    assert "blink 2026-09-27: the DVD frame is the right one." in plan
    assert "rebuild the tape and look again. blink 2026-09-27" in plan      # already a full stop: none added


# What a blink writes onto a decided item reaches the decision ledger at
# once, as it reaches the plans and the confirmed defects; the decision keeps
# the proposal it was made on, so a blink never hides a changed proposal.
def test_what_a_blink_writes_on_an_item_is_kept_in_the_ledger_at_once(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), key, ["recapture", "repair"], "plain on the DV")
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    REV.write_review_ledger(str(root), [dict(e, proposed="inspect", verdict="inconclusive")])
    run = root / "blinks" / "r"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER.replace("\n", "") + "\n"
                                     f"hi8_a\tpair\t1\t600\t601\t1.0\t1.0\t0\t600\t600\thi8_a_decided_01\t{key}\n")
    pair = BLK.Pair("pair", "hi8_a", "w", "a", {}, {}, NTSC, 5000.0)
    survey = str(run / "hi8_a_decided_01")

    def blinked(offset, at):
        BLK.record_on_plan(BLK.Save("x.json", pair, {"secs": 601.0, "offset": offset}, 600.0, at,
                                    survey, (), BLK.blink_centre(survey)))
        plan = REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key]
        (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
        assert (e["marks"], e["note"]) == (",".join(plan.marks), plan.note)
        assert (e["proposed"], e["verdict"], e["source"]) == ("inspect", "inconclusive", "page")
        return e
    e = blinked(1.0 - 1 / NTSC, "2026-10-07T15:50:00Z")                     # a frame off: misaligned
    assert e["marks"] == "recapture,repair,misaligned" and "-1 frame(s) off" in e["note"]
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER.replace("\n", "") + "\n"
                                     f"hi8_a\tpair\t1\t600\t601\t{1.0 - 1 / NTSC}\t1.0\t-1\t600\t600\t"
                                     f"hi8_a_decided_01\t{key}\n")
    e = blinked(1.0 - 1 / NTSC, "2026-10-07T15:51:00Z")                     # corrected: the right one
    assert e["marks"] == "recapture,repair" and e["note"].endswith("the DVD frame is the right one.")
    assert REV.ledger_decisions(str(root), REV.plan_rows(str(root)), {})[key] == \
        REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key]


def test_a_note_and_an_added_sentence_read_as_two():
    assert REV.add_to_note("nothing wrong in either", "blink 2026-09-29: x.") == \
        "nothing wrong in either. blink 2026-09-29: x."
    assert REV.add_to_note("a stripe?", "blink: x.") == "a stripe? blink: x."
    assert REV.add_to_note("  ", "blink: x.") == "blink: x."


# --survey: a blink wholly on each side of every break, and one at the
# middle of each interval between, none reaching into a break.
def test_a_survey_brackets_each_break_and_fills_the_gaps():
    pair = spliced_pair()                              # the model steps at DV 73.85-74.95
    recorded = [(1795.0, 1800.0)]                      # a recording break the classifier found
    spots = BLK.survey_spots(pair._replace(duration=3600.0), 10, 60, recorded)
    half = 60 / NTSC / 2
    spans = [(73.85, 74.95), (1795.0, 1800.0)]
    for kind, r in spots:
        if kind == "point":
            continue                                   # centred on its point, like --anchors
        assert not any(a - half - 1e-6 < r.dv_secs < b + half + 1e-6 for a, b in spans), (kind, r.dv_secs)
    # The splice's two anchors were accepted from the review and no blink has
    # confirmed them: each is checked at its own moment with its own offset.
    points = [r for k, r in spots if k == "point" and "break anchor" in r.note]
    assert [(round(r.dv_secs, 2), r.left_secs, r.new_offset) for r in points] == [(73.85, 73.5, -0.35), (74.95, 76.1, 1.15)]
    assert [r.note for k, r in spots if k == "point" and "archive" in r.note] == ["archive point (no provenance)"]
    kinds = [k for k, _ in spots]
    assert kinds.count("before") == 2 and kinds.count("after") == 2
    before = [r.dv_secs for k, r in spots if k == "before"]
    assert before[0] == pytest.approx(73.85 - half - 1.0) and before[1] == pytest.approx(1795.0 - half - 1.0)
    # No stretch of the tape longer than the survey's 10 minutes without a blink.
    first, last = BLK.covered(pair._replace(duration=3600.0))
    times = [first] + [r.dv_secs for _, r in spots] + [last]
    assert max(b - a for a, b in zip(times, times[1:])) <= 600.0 + 5.0      # a blink moved clear of a break
    assert [r.dv_secs for _, r in spots] == sorted(r.dv_secs for _, r in spots)


def test_a_grid_blink_on_a_break_moves_clear_or_goes():
    pair = spliced_pair()._replace(duration=1200.0)
    # a break right where the first grid blink (300 s) would sit
    spots = BLK.survey_spots(pair, 10, 60, [(299.0, 301.5)])
    grid = [r.dv_secs for k, r in spots if k == "survey"]
    breaks = [r.dv_secs for k, r in spots if k in ("before", "after")]
    assert all(min(abs(g - b) for b in breaks) >= 10.0 for g in grid)     # none repeats a break's blink
    assert not any(299.0 - 2.0 < g < 301.5 + 2.0 for g in grid)


@pytest.fixture
def walk_worker(monkeypatch):
    """Starts a Walk's worker thread; when the test ends, stops it and waits
    for it, before the test's stand-ins are undone. A worker left running
    goes on calling the real tools, and one frozen mid-print at interpreter
    exit holds stdout's lock, which aborts Python."""
    import threading
    started = []

    def start(w):
        thread = threading.Thread(target=w.work, daemon=True)
        thread.start()
        started.append((w, thread))
        return thread
    yield start
    for w, thread in started:
        w.stop()
        thread.join(timeout=10)
    assert not any(thread.is_alive() for _, thread in started)


# --walk: the blinks one after another in the browser, each save recorded in
# its blink's folder and followed by the next blink; no index page.
def test_a_walk_serves_each_blink_and_moves_on_when_saved(tmp_path, monkeypatch, walk_worker):
    import threading, urllib.request, urllib.error
    made = []

    def fake_blink(pair, region, out_dir, frames):
        os.makedirs(os.path.join(out_dir, "frames_left"), exist_ok=True)
        open(os.path.join(out_dir, "index.html"), "w").write("<html><body><p>blink</p></body></html>")
        open(os.path.join(out_dir, "frames_left", "frame_0001.jpg"), "wb").write(b"jpg")
        made.append(os.path.basename(out_dir))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    monkeypatch.setattr(BLK, "blink", fake_blink)
    monkeypatch.setattr(BLK, "field_match", lambda pair, region: None)    # the made-up pair has no media to measure
    pair = spliced_pair()
    plan = [(pair, n, BLK.spot(pair, t, 30), f"tape_survey_{n:02d}") for n, t in ((1, 300.0), (2, 900.0))]
    out = tmp_path / "run"
    w = BLK.Walk(str(out), plan, 30, {})
    walk_worker(w)
    server = BLK.ThreadingHTTPServer(("127.0.0.1", 0), w.handler())
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        import time
        for _ in range(100):                             # the worker makes them ahead of time
            if len(made) == 2:
                break
            time.sleep(0.05)
        page = urllib.request.urlopen(base + "/").read().decode()     # the first open blink
        assert "1 / 2" in page and 'window.BLINK_POST = "/save/0"' in page and "<p>blink</p>" in page
        assert urllib.request.urlopen(base + "/b/0/frames_left/frame_0001.jpg").read() == b"jpg"
        with pytest.raises(urllib.error.HTTPError):
            urllib.request.urlopen(base + "/b/0/../../../etc/passwd")
        save = {"aligned_by": "blink_compare.sh", "aligned_at": "2026-09-26T12:00:00Z", "offset": 1.15,
                "aligned_at_secs": 301.15, "survey_dir": str(out / "tape_survey_01")}
        req = urllib.request.Request(base + "/save/0", data=json.dumps(save).encode(),
                                     headers={"Content-Type": "application/json"})
        assert json.load(urllib.request.urlopen(req)) == {"next": "/b/1/"}
        assert (out / "tape_survey_01" / "pending_offset_2026-09-26T12-00-00Z.json").exists()
        assert w.first_open() == 1                       # carrying on starts at the first unsaved
        assert "2 / 2" in urllib.request.urlopen(base + "/b/1/").read().decode()
        assert "All 2 blinks done" in urllib.request.urlopen(base + "/b/2/").read().decode()
        root = tmp_path / "review"
        (root / "blinks" / "r" / "b").mkdir(parents=True)
        (root / "blinks" / "r" / "b" / "pending_offset_x.json").write_text("{}")
        assert BLK.pending_saves(str(root)) == [str(root / "blinks" / "r" / "b" / "pending_offset_x.json")]
    finally:
        server.shutdown()
        server.server_close()


# A worker left running past its walk goes on calling the real tools once a
# test's stand-ins are gone, and one frozen mid-print at interpreter exit
# holds stdout's lock, which aborts Python. stop() ends it between blinks.
def test_a_stopped_walk_worker_ends_waiting_or_between_blinks(tmp_path, monkeypatch):
    import threading
    started = threading.Event()

    def slow_blink(pair, region, out_dir, frames):
        started.set()
        w.stop()                                                     # asked to stop mid-blink
        os.makedirs(out_dir, exist_ok=True)
        open(os.path.join(out_dir, "index.html"), "w").write("<body></body>")
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    monkeypatch.setattr(BLK, "blink", slow_blink)
    monkeypatch.setattr(BLK, "field_match", lambda pair, region: None)
    pair = spliced_pair()
    plan = [(pair, n, BLK.spot(pair, t, 30), f"b{n}") for n, t in ((1, 300.0), (2, 900.0))]
    w = BLK.Walk(str(tmp_path / "walk"), plan, 30, {})
    worker = threading.Thread(target=w.work, daemon=True)
    worker.start()
    assert started.wait(5)
    worker.join(timeout=5)
    assert not worker.is_alive() and w.ready == {"b1"}                # the blink in hand finished, no other begun

    idle = BLK.Walk(str(tmp_path / "idle"), [], 30, {})               # nothing to make: waiting
    waiting = threading.Thread(target=idle.work, daemon=True)
    waiting.start()
    idle.stop()
    waiting.join(timeout=5)
    assert not waiting.is_alive()


# A walk whose server cannot start -- its port taken -- has begun no worker,
# and one that fails once its worker is running (here, opening the browser)
# stops and joins it before the error goes on: no worker outlives walk().
def test_a_walk_that_fails_to_start_leaves_no_worker(tmp_path, monkeypatch):
    import socket, threading
    walks = []

    class Recorded(BLK.Walk):
        def __init__(self, *a, **kw):
            super().__init__(*a, **kw)
            walks.append(self)

    def fake_blink(pair, region, out_dir, frames):
        os.makedirs(out_dir, exist_ok=True)
        open(os.path.join(out_dir, "index.html"), "w").write("<body></body>")
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    monkeypatch.setattr(BLK, "Walk", Recorded)
    monkeypatch.setattr(BLK, "blink", fake_blink)
    monkeypatch.setattr(BLK, "field_match", lambda pair, region: None)    # the made-up pair has no media
    def working(w):
        return [t for t in threading.enumerate() if getattr(t, "_target", None) == w.work]
    pair = spliced_pair()
    plan = [(pair, 1, BLK.spot(pair, 300.0, 30), "b1")]
    taken = socket.socket()
    taken.bind(("127.0.0.1", 0))
    taken.listen()
    args = SimpleNamespace(port=taken.getsockname()[1], frames=30, root=str(tmp_path / "review"),
                           no_import=True, no_open=True, downloads=str(tmp_path / "Downloads"))
    try:
        with pytest.raises(OSError):
            BLK.walk(str(tmp_path / "walk"), list(plan), args, {})
    finally:
        taken.close()
    assert len(walks) == 1 and not working(walks[0]) and not (tmp_path / "walk" / "b1").exists()

    def no_browser(url):
        raise RuntimeError("no browser")
    monkeypatch.setattr(BLK, "open_in_browser", no_browser)
    args.port, args.no_open = 0, False
    with pytest.raises(RuntimeError, match="no browser"):
        BLK.walk(str(tmp_path / "walk2"), list(plan), args, {})
    assert len(walks) == 2 and walks[1].stopping.is_set() and not working(walks[1])


def test_a_nudge_zero_save_overrules_no_point_however_near(tmp_path):
    # A point 0.05 s from a nudge-zero save and two frames from it -- the far
    # side of a break, say -- stays; the save goes on the model's line.
    root, working, accepted = blink_pair(tmp_path)
    pair = pairs_of(root)[0]
    model = json.loads(working.read_text())
    save_secs = accepted["secs"] + 0.05
    offset = CLS.offset_for_dv(model, +1, save_secs - 1.2)
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(
        pair, 1, BLK.spot(pair, save_secs - offset, 60), "capture_01", ""))
    save = BLK.Save("x.json", pair, {"secs": save_secs, "offset": round(offset, 6)}, save_secs - offset, "",
                    str(run / "capture_01"), (), BLK.blink_centre(str(run / "capture_01")))
    near = {"secs": save_secs + 0.05, "offset": offset + 2 / NTSC}
    doc = dict(model, offset_points=model["offset_points"] + [near])
    assert not BLK.nudged(save, doc)
    assert BLK.overruled(save, doc, []) == []


def test_a_change_peaking_at_exactly_one_frame_is_a_region():
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (500 - 20, 0.0), (500 + 1 / NTSC, 1 / NTSC), (520 + 1 / NTSC, 0.0), (1000, 0.0))
    regions = BLK.changed_regions(old, new, 1000, NTSC)
    assert len(regions) == 1 and regions[0].start == regions[0].end
    assert regions[0].change_frames == pytest.approx(1.0)
    placed = BLK.changed_regions(old, new, 1000, NTSC, frames=60)[0]
    assert placed.frames >= 60 and placed.dv_secs == pytest.approx(500.0, abs=1e-6)


# The page itself: a note being typed is saved before anything else is shown,
# and saves reach the server one at a time, in order. Run under node with a
# stand-in for the few elements the page uses.
PAGE_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const els = {}, posted = [];
let boxesHtml = '', boxes = [];
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {},
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() {},
    set innerHTML(h) { this._h = h; if (id === 'boxes') { boxesHtml = h; boxes = [...h.matchAll(/data-box="([^"]+)"( checked)?/g)]
      .map(m => ({dataset: {box: m[1]}, checked: !!m[2]})); } },
    get innerHTML() { return this._h || ''; }});
}
global.document = {getElementById: el, addEventListener() {},
  querySelectorAll: sel => sel === '#boxes input:checked' ? boxes.filter(b => b.checked)
    : sel === '#zoom button' ? [] : boxes};
global.window = {addEventListener() {}};
global.localStorage = {getItem: () => null, setItem() {}};
global.Image = function () {};
const items = [{key: 'k1', short: 'a', time: '00:01', action: 'repair', label: 'REPAIR', what: 'w', details: [],
  boxes: ['recapture', 'repair', 'ignore', 'undecided', 'misaligned'], marks: [], note: '', proposed: 'repair',
  stills: [{label: 'frames', url: '/s1'}, {label: 'rows', url: '/s2'}]},
  {key: 'k2', short: 'a', time: '00:02', action: 'minor', label: 'MINOR', what: 'w', details: [],
  boxes: ['ignore', 'repair', 'recapture', 'misaligned'], marks: [], note: '', stills: []}];
let slow = true, inflight = 0, maxInflight = 0;
global.fetch = (url, opts) => {
  if (url === '/api/items') return Promise.resolve({json: () => Promise.resolve(items), ok: true});
  inflight++; maxInflight = Math.max(maxInflight, inflight);
  const body = JSON.parse(opts.body), wait = slow ? 50 : 0; slow = false;
  return new Promise(res => setTimeout(() => { posted.push(body); inflight--;
    res({ok: true, json: () => Promise.resolve({saved: body.key})}); }, wait));
};
el('filter').value = 'all';          // a select starts on its first option
eval(script);
setTimeout(async () => {
  // Two quick ticks: the first request is slow; the second must wait for it.
  const box = name => boxes.find(b => b.dataset.box === name);
  box('repair').checked = true; els.boxes.onchange({target: box('repair')});
  box('misaligned').checked = true; els.boxes.onchange({target: box('misaligned')});
  // A note typed, then another view clicked at once.
  els.note.value = 'the DVD row  is a frame later'; els.note.oninput();
  await els.views.onclick({target: {dataset: {view: 'rows'}}});
  const shownBoxes = boxesHtml, noteKept = els.note.value, imgShown = els.img.src;
  // Ticking recapture clears the ignore shown by default; ticking ignore
  // clears the actions; recapture and repair go together.
  box('recapture').checked = true; els.boxes.onchange({target: box('recapture')});
  const recapture = boxes.filter(b => b.checked).map(b => b.dataset.box);
  box('repair').checked = true; els.boxes.onchange({target: box('repair')});
  const both = boxes.filter(b => b.checked).map(b => b.dataset.box);
  box('ignore').checked = true; els.boxes.onchange({target: box('ignore')});
  const ignore = boxes.filter(b => b.checked).map(b => b.dataset.box);
  // Undecided clears the rest; an action clears undecided.
  box('undecided').checked = true; els.boxes.onchange({target: box('undecided')});
  const doubt = boxes.filter(b => b.checked).map(b => b.dataset.box);
  box('repair').checked = true; els.boxes.onchange({target: box('repair')});
  const repairAgain = boxes.filter(b => b.checked).map(b => b.dataset.box);
  box('undecided').checked = true; els.boxes.onchange({target: box('undecided')});
  // Moving past an undecided finding saves it as ignore.
  await els.next.onclick();
  await new Promise(r => setTimeout(r, 30));
  await els.next.onclick();
  await new Promise(r => setTimeout(r, 30));
  // First goes back to the start; next undecided skips decided findings.
  await els.first.onclick();
  const firstTitle = els.title.textContent;
  await els.undecided.onclick();
  const undecidedTitle = els.title.textContent;
  console.log(JSON.stringify({posted, maxInflight, note: noteKept, img: imgShown, boxes: shownBoxes, firstTitle, undecidedTitle,
                              recapture, both, ignore, doubt, repairAgain}));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_page_keeps_a_typed_note_and_saves_in_order(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(PAGE_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["maxInflight"] == 1                                  # one request at a time
    assert [p["marks"] for p in out["posted"][:2]] == [["repair"], ["repair", "misaligned"]]
    assert {"key": "k1", "marks": ["repair", "misaligned"], "note": "the DVD row is a frame later"} in out["posted"]
    assert out["note"] == "the DVD row  is a frame later"         # still on the item after switching still
    assert out["img"] == "/s2"                                      # the rows view shown
    # Every box in the one order, splice greyed out with no other capture,
    # the proposal marked where it stands.
    labels = re.findall(r'<label class="box([^"]*)">\s*<input type="checkbox" data-box="(\w+)"[^>]*?( disabled)?>', out["boxes"])
    assert [b for _, b, _ in labels] == ["splice", "recapture", "repair", "ignore", "undecided", "misaligned"]
    assert [b for _, b, off in labels if off] == ["splice"]
    assert [b for cls, b, _ in labels if "proposed" in cls] == ["repair"]
    assert out["recapture"] == ["recapture", "repair", "misaligned"]     # recapture and repair go together
    assert out["both"] == ["recapture", "repair", "misaligned"]
    assert out["ignore"] == ["ignore", "misaligned"]
    assert out["doubt"] == ["undecided", "misaligned"]
    assert not set(out["doubt"]) & set(REV.DECISION_MARKS)               # not a decision: back in the next pass
    assert out["repairAgain"] == ["repair", "misaligned"]
    # Passing a finding ticked undecided does not turn it into ignore.
    assert {"key": "k1", "marks": ["ignore"], "note": "the DVD row is a frame later"} not in out["posted"]
    # k2 was never decided: passing it saved ignore.
    assert {"key": "k2", "marks": ["ignore"], "note": ""} in out["posted"]
    assert out["firstTitle"] == "a  00:01"                                # back at the first finding
    assert out["undecidedTitle"] == "a  00:01"                            # both decided: none undecided, stays


# The view and what the DV is shown with stay the reviewer's choice from
# finding to finding: a finding without that picture shows the nearest one
# it has -- the same view with the DVD, else the same comparison in another
# view -- and the choice stands for the next finding that has it.
view_harness = lambda: RETURN_HARNESS.replace(
    "setTimeout(() => console.log(", "setTimeout(() => console.log(JSON.stringify(setup.picks.map(([v, o, n]) => "
    "{ choose(v, o); return [pick(setup.items[n]), blinkWith(setup.items[n]), canBlink(setup.items[n])]; }))), 20);"
    "\nsetTimeout(() => (")


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_chosen_view_carries_to_findings_that_lack_it(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(view_harness())
    s = lambda *labels: [{"label": x, "url": "/" + x} for x in labels]
    item = lambda key, stills, compared=True: {
        "key": key, "short": "a", "time": "00:01", "action": "repair", "label": "REPAIR", "what": "w",
        "details": [], "boxes": ["repair"], "marks": [], "note": "", "blinkable": key != "k2",
        "donor_blink": key in ("k0", "k3"), "stills": stills, "compared": compared}
    donor = item("k0", s("side by side", "donor side by side", "frames around", "donor frames around",
                         "rows", "donor rows"))
    plain = item("k1", s("side by side", "frames around"))
    missed = item("k2", s("missed"), compared=False)
    mark = item("k3", s("donor side by side", "donor frames around", "missed"))       # a mark with a donor
    setup = {"items": [donor, plain, missed, mark], "stored": {}, "back": {},
             "picks": [["frames around", "donor", 0], ["frames around", "donor", 1],   # no donor: its DVD view
                       ["rows", "donor", 0], ["rows", "DVD", 1],                        # no rows: the DVD's first
                       ["rows", "DVD", 2],                                             # only the one picture
                       ["side by side", "DVD", 3], ["side by side", "donor", 3]]}      # the mark's own, its donor's
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js"), json.dumps(setup)],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    got = json.loads(r.stdout.strip().splitlines()[0])
    assert [g[0] for g in got] == [3, 1, 5, 0, 0, 2, 0]
    # The blink is against what the DV is shown with: the donor where the
    # donor is shown (and only where the finding has a donor moment), else the DVD.
    assert [g[1] for g in got] == ["donor", "dvd", "donor", "dvd", "dvd", "dvd", "donor"]
    assert got[0][2] is True and got[1][2] is True and got[4][2] is False                # a mark has no DVD blink


# A rerun leaves out the moments already blinked and saved in an earlier walk,
# but not those of the walk being carried on, nor ones set aside by hand.
def test_a_rerun_leaves_out_moments_already_blinked(tmp_path):
    root = tmp_path / "review"
    pair = spliced_pair()
    blinks = root / "blinks"

    def run(name, rows):
        d = blinks / name
        d.mkdir(parents=True)
        text = BLK.REGIONS_HEADER
        for n, (t, folder, save) in enumerate(rows, 1):
            text += BLK.regions_row(pair, n, BLK.spot(pair, t, 60), folder, "")
            (d / folder).mkdir()
            if save:
                (d / folder / save).write_text("{}")
        (d / "regions.tsv").write_text(text)
        return str(d)
    run("earlier", [(300.0, "a", "saved_offset_x.json"), (900.0, "b", "pending_offset_x.json"),
                    (1500.0, "c", "rejected_offset_x.json"), (2100.0, "d", None)])
    current = run("current", [(2700.0, "e", "pending_offset_y.json")])
    plan = [(pair, n, BLK.spot(pair, t, 60), f"tape_survey_{n:02d}")
            for n, t in enumerate((300.4, 900.0, 1500.0, 2100.0, 2700.0), 1)]
    done = BLK.blinked_moments(str(root), exclude=current)
    kept, dropped = BLK.drop_blinked(plan, done)
    assert dropped == 2
    assert [e[2].dv_secs for e in kept] == [1500.0, 2100.0, 2700.0]       # set aside, unsaved, this walk's own
    assert [e[3] for e in kept] == ["tape_survey_03", "tape_survey_04", "tape_survey_05"]   # names kept


def test_a_survey_asks_only_for_intervals_and_break_sides_not_yet_blinked():
    pair = spliced_pair()._replace(duration=3600.0)       # the model steps at DV 73.85-74.95
    full = BLK.survey_spots(pair, 10, 60)
    # Saved blinks: one anywhere in the second interval (600-1200 s), one just
    # after the splice.
    done = [1000.0, 80.0]
    rest = BLK.survey_spots(pair, 10, 60, done=done)
    # The blinks saved count: the gaps are measured between them and the
    # moments asked for, and no stretch is left longer than 10 minutes.
    first, last = BLK.covered(pair)
    times = sorted([first, last] + done + [r.dv_secs for _, r in rest])
    assert max(b - a for a, b in zip(times, times[1:])) <= 600.0 + 5.0
    # A shorter survey asks for more, filling the same gaps finer.
    finer = BLK.survey_spots(pair, 3, 60, done=done)
    times = sorted([first, last] + done + [r.dv_secs for _, r in finer])
    assert max(b - a for a, b in zip(times, times[1:])) <= 180.0 + 5.0
    assert [k for k, _ in rest if k in ("before", "after")] == ["before"]     # the after side is covered
    # Nothing saved near the splice's far side: that side is still asked for.
    assert [k for k, _ in BLK.survey_spots(pair, 10, 60, done=[60.0]) if k in ("before", "after")] == ["after"]


# Blink frames are several megabytes each and only there to be looked at:
# once a blink's save is imported they go, and the save stays the record.
def test_an_imported_blink_keeps_its_save_and_loses_its_frames(tmp_path):
    root = tmp_path / "review"
    for name, save in (("done", "saved_offset_a.json"), ("waiting", "pending_offset_a.json"), ("unsaved", None)):
        d = root / "blinks" / "r" / name
        (d / "frames_left").mkdir(parents=True)
        (d / "frames_right").mkdir()
        (d / "frames_left" / "f.jpg").write_bytes(b"x" * 1000)
        (d / "index.html").write_text("page")
        if save:
            (d / save).write_text("{}")
    cleaned, freed = BLK.clean_imported(str(root))
    assert cleaned == 1 and freed >= 1000
    done = root / "blinks" / "r" / "done"
    assert sorted(os.listdir(done)) == ["saved_offset_a.json"]
    assert (root / "blinks" / "r" / "waiting" / "frames_left").exists()      # not yet imported
    assert (root / "blinks" / "r" / "unsaved" / "index.html").exists()      # a walk may carry on


def test_nothing_outside_the_blink_tree_is_moved_or_deleted(tmp_path):
    root = tmp_path / "review"
    blinks = root / "blinks"
    outside = tmp_path / "outside"
    (outside / "frames_left").mkdir(parents=True)
    (outside / "frames_left" / "keep.jpg").write_bytes(b"x")
    (outside / "saved_offset_a.json").write_text("{}")
    (blinks / "run").mkdir(parents=True)
    # A save whose blink folder reads as inside but resolves outside.
    sneaky = tmp_path / "alignment.json"
    sneaky.write_text(json.dumps({"aligned_by": "blink_compare.sh", "left_file": "dvd.mpg", "right_file": "capture.dv",
                                  "aligned_at_secs": 101.0, "offset": 1.0,
                                  "survey_dir": str(blinks) + "/../../outside"}))
    pair = spliced_pair()._replace(new={"left_file": "dvd.mpg", "right_file": "capture.dv", "offset_points": []})
    saves, complaints = BLK.blink_saves(str(root), [str(sneaky)], [pair])
    assert saves == [] and complaints and "not inside" in complaints[0]
    assert BLK.blink_folder(str(root), str(blinks) + "/../../outside") == ""
    # A run folder that is a link out of the tree is not cleaned through.
    os.symlink(outside.parent, blinks / "linked")
    BLK.clean_imported(str(root))
    assert (outside / "frames_left" / "keep.jpg").exists()
    real = blinks / "run" / "b"
    real.mkdir()
    assert BLK.blink_folder(str(root), str(real)) == os.path.realpath(real)


def test_a_resumed_walk_does_not_remake_blinks_already_saved(tmp_path, monkeypatch, walk_worker):
    made = []

    def fake_blink(pair, region, out_dir, frames):
        os.makedirs(out_dir, exist_ok=True)
        open(os.path.join(out_dir, "index.html"), "w").write("<body></body>")
        made.append(os.path.basename(out_dir))
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    monkeypatch.setattr(BLK, "blink", fake_blink)
    monkeypatch.setattr(BLK, "field_match", lambda pair, region: None)    # the made-up pair has no media to measure
    pair = spliced_pair()
    plan = [(pair, n, BLK.spot(pair, t, 30), f"b{n}") for n, t in ((1, 300.0), (2, 900.0))]
    out = tmp_path / "walk"
    (out / "b1").mkdir(parents=True)
    (out / "b1" / "saved_offset_x.json").write_text("{}")         # saved, imported and cleaned
    w = BLK.Walk(str(out), plan, 30, {})
    assert w.current == 1
    import time
    walk_worker(w)
    for _ in range(100):
        if made:
            break
        time.sleep(0.02)
    time.sleep(0.1)
    assert made == ["b2"]                                            # the open one, not the saved one
    w.page(0)                                                        # gone back to explicitly
    for _ in range(100):
        if "b1" in made:
            break
        time.sleep(0.02)
    assert made == ["b2", "b1"]
    assert w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "t"}) == "/b/1/"


def test_a_saved_moment_does_not_cover_one_across_a_break():
    old = model((0, 0.0), (1000, 0.0))
    # a break at DV 100.0-100.2: the offset steps by half a second
    new = model((0, 0.0), (100.0, 0.0), (100.2 + 0.5, 0.5), (1000 + 0.5, 0.5))
    pair = BLK.Pair("p", "t", "w", "a", old, new, NTSC, 1000.0)
    plan = [(pair, 1, BLK.spot(pair, 100.0, 30), "before"), (pair, 2, BLK.spot(pair, 100.2, 30), "after")]
    kept, dropped = BLK.drop_blinked(plan, {"t": [100.0]})
    assert dropped == 1 and [e[3] for e in kept] == ["after"]
    # Inside the step: a save of the moment's own frame covers it; one a few
    # frames away, the step between, does not.
    inside = [(pair, 1, BLK.spot(pair, 100.1, 30), "inside")]
    assert BLK.drop_blinked(inside, {"t": [100.1]}) == ([], 1)
    assert BLK.drop_blinked(inside, {"t": [100.0]}) == (inside, 0)


def test_a_download_waiting_for_import_counts_as_blinked(tmp_path):
    root = tmp_path / "review"
    pair = spliced_pair()
    run = root / "blinks" / "r"
    (run / "b").mkdir(parents=True)
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pair, 1, BLK.spot(pair, 900.0, 30), "b", ""))
    downloads = tmp_path / "Downloads"
    downloads.mkdir()
    assert BLK.blinked_moments(str(root), downloads=str(downloads)) == {}
    (downloads / "alignment (3).json").write_text(json.dumps({"aligned_by": "blink_compare.sh",
                                                              "survey_dir": str(run / "b")}))
    assert BLK.blinked_moments(str(root), downloads=str(downloads)) == {"tape": [900.0]}


def test_only_points_no_blink_has_measured_or_confirmed_are_checked():
    pair = spliced_pair()
    new = dict(pair.new)
    pts = [dict(p) for p in new["offset_points"]]
    pts[1]["blink_confirmed_at"] = "2026-09-26T10:00:00Z"                     # a blink confirmed it
    pts.append({"secs": 900.0, "offset": 1.15, "saved_by": "blink_compare.sh, x", "reviewed_at": "t"})   # a blink's own
    pts.append({"secs": 1500.0, "offset": 1.2, "reviewed_at": "t",
                "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #9"})
    new["offset_points"] = sorted(pts, key=lambda p: p["secs"])
    spots = BLK.point_spots(pair._replace(new=new), 30)
    # The archive's own point at 0 s is checked as well, and one of no known
    # source; the blink-confirmed anchor and the blink's own reading are not.
    assert [(r.left_secs, r.note.split(":")[0]) for r in spots] == [
        (0.0, "archive point (no provenance)"), (76.1, "review-accepted break anchor after a break"),
        (1500.0, "review-accepted defect point"), (5000.0, "point (no provenance)")]
    short = pair._replace(new=new, duration=4000.0)
    assert 5000.0 not in [r.left_secs for r in BLK.reachable_points(short, 30)]   # beyond the tape: not blinked
    assert [r.left_secs for r in BLK.unreachable_points(short, 30)] == [5000.0]   # named instead


# A point's own check can replace an archive point (in the working alignment;
# the archive file changes only with --copy-alignments), and records the confirmation
# on it at nudge 0; a blink elsewhere leaves archive points to their checks.
def test_a_check_at_an_archive_point_confirms_or_replaces_it(tmp_path):
    root, working, accepted = blink_pair(tmp_path)
    archive_point = {"secs": 1000.0, "offset": 1.0}
    run = root / "blinks" / "s"
    run.mkdir(parents=True)
    pair = pairs_of(root)[0]
    region = BLK.Region(999.0, 999.0, 999.0, 1000.0, 1.0, 1.0, NTSC, 30, "archive point")
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pair, 1, region, "p1", ""))

    def download(offset, stamp):
        return json.dumps({"aligned_by": "blink_compare.sh", "survey_dir": str(run / "p1"), "left_file": "dvd.mpg",
                           "right_file": "capture.dv", "aligned_at_secs": 1000.0, "offset": offset,
                           "aligned_at": stamp})
    (run / "p1").mkdir()
    saved = tmp_path / "alignment.json"
    saved.write_text(download(1.0, "2026-09-27T10:00:00Z"))
    BLK.import_saves(str(root), [str(saved)], pairs_of(root))      # nudge 0
    points = json.loads(working.read_text())["offset_points"]
    kept = [p for p in points if REV.same_alignment_point(p, archive_point)]
    assert len(kept) == 1 and kept[0].get("blink_confirmed_at")
    # Nudged two frames at the same moment, in a later check: it replaces the point.
    for p in points:
        p.pop("blink_confirmed_at", None)
        p.pop("blink_confirmed_by", None)
    working.write_text(json.dumps(dict(json.loads(working.read_text()), offset_points=points)))
    saved.write_text(download(round(1.0 + 2 / NTSC, 6), "2026-09-27T11:00:00Z"))
    BLK.import_saves(str(root), [str(saved)], pairs_of(root))
    points = json.loads(working.read_text())["offset_points"]
    assert not any(REV.same_alignment_point(p, archive_point) for p in points)
    assert any(abs(p["offset"] - (1.0 + 2 / NTSC)) < 1e-6 and p["saved_by"].startswith("blink_compare.sh") for p in points)
    assert any(REV.same_alignment_point(p, archive_point) for p in REV.declined_points(str(working)))
    assert json.loads((tmp_path / "pair.annotations" / "alignment.json").read_text())["offset_points"][-1] == archive_point


# A blink decides only the point it was made to check. A nudged blink that
# disagrees with a point nearby leaves it to a blink of its own: the import
# never asks and never removes it.
def test_a_nudged_blink_leaves_a_nearby_point_to_its_own_check(tmp_path, capsys):
    root, working, accepted = blink_pair(tmp_path)          # a review-accepted point at 101 s
    saved = blink_download(root, tmp_path / "alignment.json", 105.0, 1.0)
    assert BLK.import_saves(str(root), [saved], pairs_of(root)) == 0
    points = json.loads(working.read_text())["offset_points"]
    assert any(REV.same_alignment_point(p, accepted) for p in points)
    blink = [p for p in points if p["secs"] == 105.0][0]
    assert blink["saved_by"].startswith("blink_compare.sh") and blink["extraction_revision"] == "fixed-target-preroll-v2"
    assert REV.declined_points(str(working)) == []
    assert "1 point(s) nearby disagree with it" in capsys.readouterr().out
    # The point is on the list of points to check, at its own moment.
    assert 101.0 in [r.left_secs for r in BLK.point_spots(pairs_of(root)[0], 30)]
    kept = receipts(root)
    assert not os.path.exists(saved) and len(kept) == 1
    before = working.read_bytes()
    assert BLK.import_saves(str(root), kept, pairs_of(root)) == 0             # again: nothing changes
    assert working.read_bytes() == before


@pytest.mark.parametrize("same_name", [False, True])
def test_a_blink_reading_contradicted_later_is_checked_again(tmp_path, monkeypatch, capsys, same_name):
    from datetime import datetime

    clock = ["2026-09-23T20:00:00+00:00"]

    class Clock(datetime):
        @classmethod
        def now(cls, tz=None):
            return datetime.fromisoformat(clock[0])

    monkeypatch.setattr(BLK, "datetime", Clock)
    root, working, accepted = blink_pair(tmp_path)
    doc = json.loads(working.read_text())
    name = f"capture_contested_01_{BLK.hms(104.0 - 1.2).replace(':', '-')}"
    earlier = {"secs": 104.0, "offset": 1.2, "saved_by": f"blink_compare.sh, {name if same_name else 'earlier'}",
               "saved_at": "2026-09-20T00:00:00Z", "reviewed_at": "2026-09-20T00:00:00Z"}
    doc["offset_points"] = sorted(doc["offset_points"] + [earlier], key=lambda p: p["secs"])
    working.write_text(json.dumps(doc))
    pair = pairs_of(root)[0]
    assert 104.0 not in [r.left_secs for r in BLK.point_spots(pair, 30)]    # a blink's reading: settled
    saved = blink_download(root, tmp_path / "alignment.json", 106.0, 1.0)   # 6 frames from it, 2 s away
    BLK.import_saves(str(root), [saved], pairs_of(root))
    got = [p for p in json.loads(working.read_text())["offset_points"] if p["secs"] == 104.0][0]
    assert got["contested_at"] and got["contested_by"].startswith("the blink at DV 00:01:45")
    spot = [r for r in BLK.point_spots(pairs_of(root)[0], 30) if r.left_secs == 104.0]
    assert spot and spot[0].note.startswith("point contested by the blink at DV") and spot[0].contested
    # Its own reading is a blink at its moment -- in a tree, its save in a
    # blink folder -- which does not settle it: the points and the survey
    # both offer it, and the build counts it.
    monkeypatch.setattr(BLK, "every_pair", lambda root, *a, **k: pairs_of(root))
    own_blink = {pairs_of(root)[0].tape: [104.0 - 1.2]}
    monkeypatch.setattr(BLK, "covered_moments", lambda *a, **k: own_blink)
    for mode in (["--points"], ["--survey"]):
        monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), *mode, "--list"])
        assert BLK.main() == 0
        out = capsys.readouterr().out
        assert "point contested by the blink at DV" in out and "already measured are left out" not in out, mode
    tape = pairs_of(root)[0].tape
    assert BLK.survey_to_blink(str(root)).get(tape, 0) >= 1
    # Import its actual check, then repeat the contest and check in another
    # run with the same generated name. An old receipt cannot settle the
    # new contest, but a fresh save must, even though its name is unchanged.
    def check(run, at):
        saved = blink_download(root, tmp_path / "check.json", 104.0, 1.2, at=at)
        data = json.loads(Path(saved).read_text())
        data["survey_dir"] = str(root / "blinks" / run / name)
        Path(saved).write_text(json.dumps(data))
        return saved

    clock[0] = "2026-09-24T21:00:00+00:00"
    assert BLK.import_saves(str(root), [check("check1", "2026-09-24T20:00:00Z")], pairs_of(root)) == 0
    assert not [r for r in BLK.point_spots(pairs_of(root)[0], 30) if r.left_secs == 104.0]
    kept = list((root / "blinks" / "check1" / name).glob("saved_offset_*.json"))
    assert len(kept) == 1
    doc = json.loads(working.read_text())
    for q in doc["offset_points"]:
        if q["secs"] == 104.0:
            q["contested_at"] = "2026-09-25T20:00:00Z"
    working.write_text(json.dumps(doc))
    before = working.read_bytes()
    clock[0] = "2026-09-26T21:00:00+00:00"
    assert BLK.import_saves(str(root), [str(kept[0])], pairs_of(root)) == 0
    assert working.read_bytes() == before
    assert any(r.contested for r in BLK.point_spots(pairs_of(root)[0], 30) if r.left_secs == 104.0)
    assert BLK.import_saves(str(root), [check("check2", "2026-09-25T20:00:00.500Z")], pairs_of(root)) == 0
    assert not [r for r in BLK.point_spots(pairs_of(root)[0], 30) if r.left_secs == 104.0]
    before = working.read_bytes()
    kept = list((root / "blinks" / "check2" / name).glob("saved_offset_*.json"))
    assert BLK.import_saves(str(root), [str(kept[0])], pairs_of(root)) == 0
    assert working.read_bytes() == before and kept[0].exists()
    capsys.readouterr()
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--points", "--list"])
    assert BLK.main() == 0
    assert "point contested by" not in capsys.readouterr().out


def test_a_point_across_a_break_is_not_contradicted():
    old = model((0, 0.0), (1000, 0.0))
    new = model((0, 0.0), (100.0, 0.0), (100.2 + 0.5, 0.5), (1000 + 0.5, 0.5))   # a step at DV 100-100.2
    pair = BLK.Pair("p", "t", "w", "a", old, new, NTSC, 1000.0)
    save = BLK.Save("x", pair, {"secs": 103.0, "offset": 0.6}, 102.4, "", "s", (), 0.5)   # nudged 3 frames
    assert [p["secs"] for p in BLK.contradicted(save, new)] == [100.7]      # the far side's point is not
    before_break = BLK.Save("x", pair, {"secs": 99.0, "offset": 0.1}, 98.9, "", "s", (), 0.0)
    assert [p["secs"] for p in BLK.contradicted(before_break, new)] == [100.0]


def test_a_save_that_cannot_be_installed_stays_where_it_is(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    saved = blink_download(root, tmp_path / "alignment.json", 105.0, 1.0)
    data = json.loads(open(saved).read())
    data["right_file"] = "another.dv"                                        # no pair has these files
    open(saved, "w").write(json.dumps(data))
    assert BLK.import_saves(str(root), [saved], pairs_of(root)) == 1
    assert os.path.exists(saved) and receipts(root) == []


# In a walk, a nudged save that disagrees with a point nearby puts a check of
# that point next, rather than leaving a question for the import.
def test_a_walk_puts_a_check_after_a_save_that_contradicts_a_point(tmp_path):
    pair = spliced_pair()
    new = dict(pair.new)
    new["offset_points"] = sorted(new["offset_points"] + [{"secs": 301.15, "offset": 1.15,
                                                             "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #4"}],
                                  key=lambda p: p["secs"])
    pair = pair._replace(new=new)
    plan = [(pair, n, BLK.spot(pair, t, 30), f"tape_survey_{n:02d}") for n, t in ((1, 305.0), (2, 900.0))]
    out = tmp_path / "walk"
    for _, _, region, name in plan:
        (out / name).mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER + "".join(BLK.regions_row(pair, n, r, name, "")
                                                                  for pair, n, r, name in plan))
    w = BLK.Walk(str(out), plan, 30, {})
    nudged = {"aligned_by": "blink_compare.sh", "aligned_at": "2026-09-27T10:00:00Z",
              "aligned_at_secs": 306.15, "offset": round(1.15 + 3 / NTSC, 6)}           # 3 frames off the model
    assert w.save(0, nudged) == "/b/1/"
    check = w.plan[1]
    assert check[3].startswith("tape_check_") and check[2].left_secs == 301.15 and check[2].new_offset == 1.15
    assert check[2].note.startswith("check: -3 frame(s) from your save at DV 00:05:04.900")
    assert "tape_check_" in (out / "regions.tsv").read_text()
    assert w.plan[2][3] == "tape_survey_02"
    # Saved again (at a later moment) it does not add the same check twice.
    assert w.add_checks(0, nudged) == []
    # Carried on later with a plan made afresh, the check is walked again.
    (out / check[3]).mkdir()
    fresh = [(pair, n, BLK.spot(pair, t, 30), f"tape_survey_{n:02d}") for n, t in ((1, 305.0), (2, 900.0))]
    resumed = BLK.restore_checks(str(out), fresh, 30)
    assert [e[3] for e in resumed] == [check[3], "tape_survey_01", "tape_survey_02"]   # in time order
    assert resumed[1][2].new_offset == pytest.approx(1.15)


# A walk installs a tape's saves as soon as it moves off that tape, so a
# problem shows while the tape is fresh; the bar of the next blink says how
# the import went, and so does the terminal, in one line and the saves that
# need a look -- the full report goes to import.log. Past its last blink the
# walk has ended.
def test_a_walk_imports_each_tape_as_it_leaves_it(tmp_path, monkeypatch, capsys):
    calls = []

    def fake_import(root, files, pairs):
        calls.append(sorted(os.path.basename(os.path.dirname(f)) for f in files))
        print("\ntape: blink at DV 00:05:00.000  offset +1.000 s (pending_offset_x.json)")
        print("  Installed; it agrees with the model, which it leaves unchanged.")
        print("  Kept:  /somewhere/saved_offset_x.json")
        print("\ntape: blink at DV 00:15:00.000  offset +1.033 s (pending_offset_x.json)")
        print("  Installed.")
        print("  1 point(s) nearby disagree with it; each is decided by a blink of its own")
        print("  Plan:  a  00:15:00.000  line: blink 2026-10-26: the DVD frame was +1 frame(s) off")
        print("  Freed: 10 MB of frames; the save and regions.tsv remain")
        return 0
    monkeypatch.setattr(BLK, "import_saves", fake_import)
    monkeypatch.setattr(BLK, "every_pair", lambda root: [])
    a, b = spliced_pair(), spliced_pair()._replace(tape="other")
    plan = [(a, 1, BLK.spot(a, 300.0, 30), "a1"), (a, 2, BLK.spot(a, 900.0, 30), "a2"),
            (b, 1, BLK.spot(b, 300.0, 30), "b1")]
    root = tmp_path / "review"
    out = root / "blinks" / "walk"
    for _, _, _, name in plan:
        (out / name).mkdir(parents=True)
    w = BLK.Walk(str(out), plan, 30, {}, root=str(root))
    w.page(0)
    (out / "a1" / "pending_offset_x.json").write_text("{}")
    w.page(1)
    assert calls == []                                       # still on the first tape
    (out / "a2" / "pending_offset_x.json").write_text("{}")
    w.page(2)                                                 # onto the next tape
    assert calls == [["a1", "a2"]]
    bar = w.bar(2)
    summary = "tape: imported 2 save(s) -- 1 agree with the model, 1 correct it, 0 confirmed, 1 with nearby points to check"
    assert summary in bar
    assert "#1f5a32" in bar                                   # no error: green
    assert "imported" not in w.bar(1)                         # only on the first blink after the move
    assert capsys.readouterr().out.splitlines() == [
        summary, "  tape: blink at DV 00:15:00.000  offset +1.033 s (pending_offset_x.json)", "    Installed.",
        "    1 point(s) nearby disagree with it; each is decided by a blink of its own",
        "    Plan:  a  00:15:00.000  line: blink 2026-10-26: the DVD frame was +1 frame(s) off"]
    w.page(2)
    assert len(calls) == 1                                    # a reload does not import again
    log = (out / "import.log").read_text()
    assert "import of tape" in log and "Kept:  /somewhere/saved_offset_x.json" in log

    def failing(root, files, pairs):
        print("  [ERROR] not installed: something")
        return 1
    monkeypatch.setattr(BLK, "import_saves", failing)
    (out / "b1" / "pending_offset_x.json").write_text("{}")
    assert not w.finished.is_set()
    w.page(3)                                                 # past the last blink
    assert "ERROR(S): see import.log" in w.notice[1]
    assert w.finished.is_set()                                # the walk ends, and says what is next


# A jump between verified readings with no recording break between them is
# bisected: a blink halfway, then halfway again on whichever side still
# disagrees, until the jump lies within BISECT_DONE seconds.
def test_a_jump_with_no_break_between_is_bisected():
    readings = [(100.0, 1.0), (700.0, 1.0 + 0.4 / NTSC), (820.0, 1.0 + 6 / NTSC), (1500.0, 1.0 + 6.5 / NTSC)]
    jumps = BLK.unexplained_jumps(readings, NTSC, [])
    assert [(t1, t2) for t1, _, t2, _ in jumps] == [(700.0, 820.0)]            # drift under a frame is not a jump
    assert BLK.unexplained_jumps(readings, NTSC, [(750.0, 752.0)]) == []         # a recording break explains it
    assert BLK.unexplained_jumps([(100.0, 1.0), (103.0, 1.2)], NTSC, []) == []   # already within BISECT_DONE
    pair = spliced_pair()
    r = BLK.bisect_spot(pair, *jumps[0], 60)
    assert r.dv_secs == 760.0 and r.new_offset == pytest.approx(1.0 + 3.2 / NTSC)
    assert r.frames // 2 >= 2.8 + 30                                             # reaches both sides' offsets


def test_a_walk_narrows_a_jump_until_it_is_located(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    first = (pair, 1, BLK.spot(pair, 1200.0, 30), "t_survey_01")
    (out / first[3]).mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [first], 30, {}, readings={"tape": [(600.0, 1.15)]}, breaks={"tape": []})
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 1200.0 + 1.35, "offset": 1.35}
    w.save(0, save)                                                              # 6 frames from 600 s: jump
    assert len(w.plan) == 2 and w.plan[1][3].startswith("tape_bisect_") and w.plan[1][2].dv_secs == 900.0
    # Judged at 900 s the pictures match the earlier side: the jump is after it.
    (out / w.plan[1][3]).mkdir()
    w.save(1, {"aligned_by": "blink_compare.sh", "aligned_at": "b", "aligned_at_secs": 900.0 + 1.15, "offset": 1.15})
    assert w.plan[2][2].dv_secs == 1050.0                                        # halfway between 900 and 1200
    # Carried on until the two sides are within BISECT_DONE: no more.
    w.readings["tape"] = [(1197.0, 1.15), (1200.0, 1.35)]
    w.plan.append((pair, 9, BLK.spot(pair, 1198.5, 30), "t_last"))
    (out / "t_last").mkdir()
    before = len(w.plan)
    w.add_bisections(len(w.plan) - 1, {"aligned_at_secs": 1198.5 + 1.35, "offset": 1.35})
    assert len(w.plan) == before


def test_a_bisection_blink_goes_where_the_picture_moves(monkeypatch):
    monkeypatch.setattr(BLK, "motion", lambda pair, t, frames: {5: 0.3, 6: 2.5}.get(int(t // 100), 0.4))
    pair = spliced_pair()
    r = BLK.bisect_region(pair, 200.0, 1.0, 1000.0, 1.6, 30)
    assert 600.0 <= r.dv_secs < 700.0 and r.new_offset == pytest.approx(1.3)     # the moving stretch
    assert BLK.jump_frames(r) == pytest.approx(0.6 * NTSC, abs=0.05)
    # Nothing moves: halfway, as before.
    monkeypatch.setattr(BLK, "motion", lambda pair, t, frames: 0.0)
    assert BLK.bisect_region(pair, 200.0, 1.0, 1000.0, 1.6, 30).dv_secs == 600.0


def test_a_bisection_blink_is_not_saved_at_nudge_0(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    r = BLK.bisect_spot(pair, 700.0, 1.0, 820.0, 1.6, 60)
    (out / "b").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, r, "b")], 30, {}, readings={"tape": []}, breaks={"tape": []})
    halfway = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 760.0 + 1.3, "offset": 1.3}
    with pytest.raises(ValueError, match="nudge 0"):
        w.save(0, halfway)                               # neither side's offset: the reviewer could not tell
    assert not list((out / "b").glob("pending_offset_*"))
    w.save(0, dict(halfway, offset=1.6, aligned_at_secs=761.6))
    assert list((out / "b").glob("pending_offset_*"))


# A save that jumps from the readings either side, which agree with each
# other, with no break between, is the one out of line: refused once with the
# reason, kept when saved again at the same nudge -- never bisected towards.
def test_a_save_out_of_line_with_agreeing_neighbours_is_questioned(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    (out / "p").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    readings = {"tape": [(2961.6, 0.144), (3501.8, 0.160)]}
    w = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 2973.4, 30), "p")], 30, {}, readings=readings, breaks={"tape": []})
    rail = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 2973.4 + 0.264, "offset": 0.264}
    with pytest.raises(ValueError, match="agree with each other"):
        w.save(0, rail)                                   # 3.6 and 3.1 frames off two readings that agree
    assert not list((out / "p").glob("pending_offset_*")) and len(w.plan) == 1
    w.save(0, rail)                                       # saved again at the same nudge: kept
    assert list((out / "p").glob("pending_offset_*"))
    # In line with its neighbours: kept at once.
    (out / "q").mkdir()
    w2 = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 2973.4, 30), "q")], 30, {}, readings=readings,
                  breaks={"tape": []})
    w2.save(0, dict(rail, offset=0.156, aligned_at_secs=2973.4 + 0.156))
    assert list((out / "q").glob("pending_offset_*"))
    # A recording break between the neighbours explains a step: not questioned.
    (out / "r").mkdir()
    w3 = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 2973.4, 30), "r")], 30, {}, readings=readings,
                  breaks={"tape": [(2980.0, 2981.0)]})
    w3.save(0, dict(rail, aligned_at="c"))
    assert list((out / "r").glob("pending_offset_*"))


def test_cant_tell_moves_a_blink_to_movement(tmp_path, monkeypatch):
    monkeypatch.setattr(BLK, "motion", lambda pair, t, frames: 3.0 if 400.0 <= t < 450.0 else 0.2)
    pair = spliced_pair()
    grid = BLK.spot(pair, 300.0, 30)._replace(start=0.0, end=600.0, note="every 10 min")
    point = BLK.spot(pair, 200.0, 30)._replace(note="archive point")
    out = tmp_path / "walk"
    for name in ("t_grid", "t_point"):
        write_strip(out / name, False)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, point, "t_point"), (pair, 2, grid, "t_grid")], 30, {})
    assert w.move(0) == "/b/0/" and "ERROR" in w.notice[1] and w.plan[0][3] == "t_point"   # a point stays
    assert w.move(1) == "/b/1/"
    name, region = w.plan[1][3], w.plan[1][2]
    assert name.startswith("tape_moved_") and 400.0 <= region.dv_secs < 450.0
    assert region.note.startswith("every 10 min (moved from DV 00:05:00.000: too still there)")
    assert (out / "t_grid" / "still.json").exists() and not (out / "t_grid" / "frames_left").exists()
    assert w.stills["tape"] == [300.0]
    # A later walk that plans a blink at the still moment moves it before making it.
    w2 = BLK.Walk(str(out), [(pair, 2, grid, "t_grid2")], 30, {}, stills={"tape": [300.0]})
    assert 400.0 <= w2.away_from_still(w2.plan[0])[2].dv_secs < 450.0
    # Carried on, the still blink counts as done; its replacement is walked.
    assert w.done(1) is False and w.still(1) is False
    w.plan.insert(1, (pair, 2, grid, "t_grid"))
    assert w.done(1) and w.first_open() == 0


def test_a_stretch_without_picture_explains_a_jump(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    first = (pair, 1, BLK.spot(pair, 1200.0, 30), "t_survey_01")
    (out / first[3]).mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [first], 30, {}, readings={"tape": [(1190.0, 1.15)]}, breaks={"tape": [(1195.0, 1195.0)]})
    w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 1200.0 + 1.35, "offset": 1.35})
    assert len(w.plan) == 1                                                      # the gap at 1195 s is the jump


def test_fields_find_an_offset_between_two_nudges():
    rng = np.random.default_rng(5)
    e = rng.normal(size=(120, 50))
    d = e[7:87] + rng.normal(scale=0.1, size=(80, 50))
    k, distance, neighbour, clear = BLK.field_shift(d, e)
    assert k == 7 and clear and neighbour > distance                 # odd: half a frame from any pairing
    still = np.ones((120, 50))
    assert not BLK.field_shift(still[:80], still)[3]                 # nothing moves: no clear match


def test_between_two_nudges_saves_the_field_match_beside_the_nudge(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    (out / "b").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 300.0, 30), "b")], 30, {})
    assert "between two nudges" not in w.bar(0)                        # not until the blink is made
    w.ready.add("b")
    assert "BLINK_BETWEEN=true" in w.bar(0) and "fields match at" not in w.bar(0)
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 298.7, "offset": -1.3546,
            "between_nudges": True}
    field = out / "b" / "field.json"
    for m, why in [({"offset": None}, "no clear match"),
                   ({"offset": -1.369228, "between": True, "clear": False}, "no clear match"),
                   ({"offset": -1.46, "between": True, "clear": True}, "more than 3 frames")]:
        field.write_text(json.dumps(m))
        with pytest.raises(ValueError, match=why):
            w.save(0, save)
    assert not list((out / "b").glob("pending_offset_*"))
    field.write_text(json.dumps({"offset": -1.369228, "between": True, "clear": True}))
    w.save(0, save)
    (saved,) = [json.loads(p.read_text()) for p in (out / "b").glob("pending_offset_*")]
    assert saved["offset"] == -1.369228 and saved["nudged_offset"] == -1.3546
    assert saved["measured_by"].startswith("field match (between two nudges)")
    # From two and a half frames away, the fields still find it.
    for f in (out / "b").glob("pending_offset_*"):
        f.unlink()
    w.save(0, dict(save, offset=-1.285))
    (saved,) = [json.loads(p.read_text()) for p in (out / "b").glob("pending_offset_*")]
    assert saved["offset"] == -1.369228
    # Matched on a frame after all: that frame is saved.
    for f in (out / "b").glob("pending_offset_*"):
        f.unlink()
    field.write_text(json.dumps({"offset": -1.3546, "between": False, "clear": True}))
    w.save(0, dict(save, offset=-1.388))
    (saved,) = [json.loads(p.read_text()) for p in (out / "b").glob("pending_offset_*")]
    assert saved["offset"] == -1.3546 and saved["measured_by"].startswith("field match (on a nudge)")


def test_a_field_measured_save_is_a_measurement(tmp_path):
    pair = spliced_pair()
    r = BLK.bisect_spot(pair, 700.0, 1.0, 820.0, 1.6, 60)
    out = tmp_path / "walk"
    (out / "b").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, r, "b")], 30, {}, readings={"tape": []}, breaks={"tape": []})
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 761.3, "offset": 1.3,
            "measured_by": "field match, blink_alignment_changes"}
    w.save(0, save)                                                   # at the halfway offset, but measured
    assert list((out / "b").glob("pending_offset_*"))
    working = {"left_file": "dvd", "offset_points": [{"secs": 760.0, "offset": 1.3}]}
    half_frame = 0.5 / pair.fps
    near = BLK.Save("p", pair, {"secs": 760.0, "offset": 1.3 + half_frame, "measured_by": "field match"},
                    760.0 - 1.3, "a", "b", centre=1.3 + half_frame)
    assert BLK.nudged(near, working)                                  # a field from the model: it moves it
    unmeasured = near._replace(point={"secs": 760.0, "offset": 1.3 + half_frame})
    assert not BLK.nudged(unmeasured, working)                        # the same offset at nudge 0 confirms


def test_a_resumed_walk_keeps_its_bisections_as_they_were_placed(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    r = BLK.bisect_spot(pair, 700.0, 1.0, 820.0, 1.0 + 6 / NTSC, 30)
    (out / "tape_bisect_09_00-12-40.000").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pair, 1, r, "tape_bisect_09_00-12-40.000", ""))
    first = (pair, 1, BLK.spot(pair, 600.0, 60), "tape_survey_01")
    (_, (_, _, back, name)) = BLK.restore_checks(str(out), [first], 60)
    assert (back.start, back.end, back.frames, back.note) == (r.start, r.end, r.frames, r.note)
    assert back.new_offset == pytest.approx(r.new_offset, abs=1e-6) and BLK.jump_frames(back) == pytest.approx(6.0)
    w = BLK.Walk(str(out), [(pair, 1, back, name)], 60, {})
    with pytest.raises(ValueError, match="nudge 0"):                     # still a bisection
        w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 761.1,
                   "offset": r.new_offset})


def test_a_field_measured_correction_under_half_a_frame_is_not_a_confirmation():
    pair = spliced_pair()
    working = {"left_file": "dvd", "offset_points": [{"secs": 900.0, "offset": 1.15}]}
    point = {"secs": 900.0, "offset": 1.15 + 0.3 / NTSC, "measured_by": "field match (between two nudges)"}
    save = BLK.Save("p", pair, point, 900.0 - point["offset"], "a", "b", centre=1.15)
    assert BLK.confirmed(save, working) == [] and BLK.nudged(save, working)
    by_eye = save._replace(point={"secs": 900.0, "offset": 1.15 + 0.3 / NTSC})
    assert BLK.confirmed(by_eye, working) and not BLK.nudged(by_eye, working)


def test_drift_is_not_a_jump():
    two_frames_in_ten_minutes = [(0.0, 1.0), (600.0, 1.0 + 2 / NTSC)]
    assert BLK.unexplained_jumps(two_frames_in_ten_minutes, NTSC, []) == []
    assert BLK.unexplained_jumps([(0.0, 1.0), (600.0, 1.0 + 3 / NTSC)], NTSC, [])    # more than drift makes
    assert BLK.unexplained_jumps([(0.0, 1.0), (60.0, 1.0 + 1.5 / NTSC)], NTSC, [])   # a frame and a half in a minute


def test_dark_footage_with_detail_is_not_blank():
    rng = np.random.default_rng(1)
    dark = np.clip(rng.normal(19, 19, (48, 64)), 0, 255)
    assert not BLK.flat(dark)
    assert BLK.flat(np.clip(rng.normal(12, 3, (48, 64)), 0, 255))          # black with noise
    assert BLK.flat(np.full((48, 64), 120.0))                               # flat grey


def test_a_save_across_a_break_leaves_the_points_before_it_to_check():
    pair = spliced_pair()                                     # anchors at DV 73.85 and 74.95, a step between
    points = [round(r.dv_secs, 2) for k, r in BLK.survey_spots(pair, 10, 30, done=[74.8]) if k == "point"]
    assert 73.85 in points and 74.95 in points
    points = [round(r.dv_secs, 2) for k, r in BLK.survey_spots(pair, 10, 30, done=[74.95]) if k == "point"]
    assert 73.85 in points and 74.95 not in points


def test_a_point_already_passed_is_checked_again_when_a_save_contests_it(tmp_path):
    pair = spliced_pair()
    pair = pair._replace(new={**pair.new, "offset_points": pair.new["offset_points"] + [
        {"secs": 1000.0 + 1.15, "offset": 1.15, "saved_by": "blink_compare.sh, earlier"}]})
    out = tmp_path / "walk"
    point = BLK.spot(pair, 1000.0, 30)._replace(new_offset=1.15, left_secs=1001.15, note="archive point")
    (out / "p").mkdir(parents=True)
    (out / "p" / "pending_offset_a.json").write_text("{}")                  # saved earlier in the walk
    (out / "s").mkdir()
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, point, "p"), (pair, 2, BLK.spot(pair, 1003.0, 30), "s")], 30, {})
    added = w.add_checks(1, {"aligned_at_secs": 1003.0 + 1.35, "offset": 1.35, "aligned_at": "b"})
    assert len(added) == 1 and w.plan[2][3] == added[0]
    assert w.plan[2][2].frames == BLK.reach_frames(0.2 * NTSC, NTSC, 30)      # reaches the save's offset


def test_pal_captures_are_read_in_pal_frames(monkeypatch):
    seen = []
    monkeypatch.setattr(BLK.cls, "dv_thumbnails",
                        lambda path, first, count, size=None, frame_bytes=None: seen.append(frame_bytes) or np.zeros((0, 4)))
    pal = spliced_pair()._replace(fps=25.0)
    BLK.motion(pal, 100.0, 30)
    BLK.dv_picture(pal, 100.0, 30)
    assert set(seen) == {144000}
    BLK.motion(spliced_pair(), 100.0, 30)
    assert seen[-1] == 120000


def test_a_point_blink_reaches_the_placement_it_competes_with():
    pair = spliced_pair()
    point = BLK.Region(900.0, 900.0, 900.0, 901.15, 1.15, 1.15 - 45 / NTSC, NTSC, 60, "archive point")
    assert BLK.strip_frames(point, 60) >= 2 * (45 + 1 + 30)
    assert BLK.strip_frames(point._replace(old_offset=1.15), 60) == BLK.reach_frames(0, NTSC, 60)


def test_a_check_of_a_point_at_the_start_of_the_file_decides_that_point(tmp_path):
    # blink_compare cannot centre a strip at 0 s: the check of a point there
    # is saved a second in, and must still count as that point's check.
    old = model((0, 0.0), (5000, 0.0))
    start = {"secs": 0, "offset": 0.0, "saved_by": "automatic fixed-target-preroll recovery from user-confirmed blink"}
    new = {**old, "offset_points": [start, {"secs": 30.0, "offset": 0.1}, {"secs": 5000, "offset": 0.1}]}
    pair = BLK.Pair("pair", "tape", "w.json", "a.json", old, new, NTSC, 5000.0)
    check = BLK.Region(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, NTSC, 66, "archive point")
    out = tmp_path / "walk"
    (out / "c").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pair, 1, check, "c", ""))
    w = BLK.Walk(str(out), [(pair, 1, check, "c")], 30, {})
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 1.174322, "offset": 0.073222}
    assert w.save(0, save) == "/b/1/" and len(w.plan) == 1                  # no check of the same point again
    s = BLK.Save("p", pair, {"secs": 1.174322, "offset": 0.073222}, 1.1011, "a", str(out / "c"),
                 centre=0.0, placed=BLK.blink_placed(str(out / "c")))
    assert s.placed == 0.0
    assert BLK.overruled(s, new) == [start] and BLK.contradicted(s, new) == []


def test_a_survey_stays_where_a_part_dvd_has_pictures(monkeypatch):
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3901.4)
    pair = spliced_pair()._replace(duration=4519.6)                     # DVD left: DVD = DV + 1.15 after the splice
    first, last = BLK.covered(pair)
    assert first == pytest.approx(0.3) and last == pytest.approx(3901.4 - 1.15)   # the DVD starts 0.3 s in
    spots = BLK.survey_spots(pair, 10, 60)
    assert max(r.dv_secs + r.new_offset for _, r in spots) < 3901.4       # every blink has its DVD frame
    assert max(r.end for _, r in spots) <= last
    # A point past the DVD's end is not blinked; it is named instead.
    beyond = {"secs": 4201.15, "offset": 1.15, "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #9",
              "reviewed_at": "2026-09-23T10:00:00Z"}
    far = pair._replace(new={**pair.new, "offset_points": pair.new["offset_points"][:-1] + [beyond]
                             + pair.new["offset_points"][-1:]})
    assert all(r.dv_secs + r.new_offset < 3901.4 for _, r in BLK.survey_spots(far, 10, 60))
    # The model's closing knot at DV 4998.85 lies past the DV's last frame
    # (4519.6 s) as well: named too, and no blink beside it settles it.
    assert [round(r.dv_secs) for r in BLK.unreachable_points(far, 60)] == [4200, 4999]
    assert [round(r.dv_secs) for r in BLK.unreachable_points(far, 60, done=[4200.0, 4519.0])] == [4999]
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: None)            # unreadable: the whole DV
    assert BLK.covered(pair) == (0.0, 4519.6)


def test_a_save_before_a_recorded_break_does_not_contradict_a_point_after_it():
    # The model does not yet step at the break the classifier found; the
    # point after it is the other scene, not a disagreement.
    old = model((0, -0.42), (5000, -0.42))
    after = {"secs": 2236.503, "offset": -0.530144, "saved_by": "blink_compare.sh, earlier"}
    new = {**old, "offset_points": [{"secs": 0, "offset": -0.42}, after, {"secs": 5000, "offset": -0.53}]}
    pair = BLK.Pair("pair", "tape", "w.json", "a.json", old, new, NTSC, 5000.0)
    save = BLK.Save("p", pair, {"secs": 2229.103, "offset": 0.6409}, 2228.462, "a", "b", centre=-0.42, placed=2229.108)
    assert BLK.contradicted(save, new) == [after]                                  # without the break
    assert BLK.contradicted(save, new, [(2231.529, 2233.965)]) == []


def part_dvd_pair():
    """spliced_pair on a DVD that ends at DVD 3901.4 s (DV 3900.25), with an
    unconfirmed point at DV 4200 s the DVD does not hold."""
    pair = spliced_pair()._replace(duration=4519.6)
    beyond = {"secs": 4201.15, "offset": 1.15, "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #9",
              "reviewed_at": "2026-09-23T10:00:00Z"}
    return pair._replace(new={**pair.new, "offset_points": pair.new["offset_points"][:-1] + [beyond]
                              + pair.new["offset_points"][-1:]})


def test_a_walk_does_not_bisect_towards_a_reading_past_the_dvd(tmp_path, monkeypatch):
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3901.4)
    pair = part_dvd_pair()
    out = tmp_path / "walk"
    (out / "s").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 3800.0, 30), "s")], 30, {},
                 readings={"tape": [(4200.0, 1.6)]}, breaks={"tape": []})
    w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 3801.15, "offset": 1.15})
    assert len(w.plan) == 1                                              # no bisection at DV 4000
    w.readings["tape"] = [(3000.0, 1.6)]                                 # inside: still bisected
    w.plan.append((pair, 2, BLK.spot(pair, 3700.0, 30), "t"))
    (out / "t").mkdir()
    w.save(1, {"aligned_by": "blink_compare.sh", "aligned_at": "b", "aligned_at_secs": 3701.15, "offset": 1.15})
    assert any("_bisect_" in e[3] for e in w.plan)


def test_the_dvd_end_is_exclusive(tmp_path, monkeypatch):
    # covered() ends at the container's duration, where no frame begins.
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3901.4)
    pair = part_dvd_pair()
    last = BLK.covered(pair)[1]
    assert last == pytest.approx(3900.25)
    at_end = {"secs": 3901.4, "offset": 1.15, "saved_by": "classify_events_against_dvd 1.0.0 defect anchor, event #8",
              "reviewed_at": "2026-09-23T10:00:00Z"}
    ended = pair._replace(new={**pair.new, "offset_points": pair.new["offset_points"][:-2] + [at_end]
                               + pair.new["offset_points"][-2:]})
    assert [r.dv_secs for r in BLK.unreachable_points(ended, 60)][:1] == [pytest.approx(last)]
    assert all(r.dv_secs < last for r in BLK.reachable_points(ended, 60))
    out = tmp_path / "walk"
    (out / "s").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    for reading, bisected in ((last, False), (last - 0.5, True)):
        w = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 3700.0, 30), "s")], 30, {},
                     readings={"tape": [(reading, 1.6)]}, breaks={"tape": []})
        w.add_bisections(0, {"aligned_at_secs": 3701.15, "offset": 1.15})
        assert any("_bisect_" in e[3] for e in w.plan) is bisected


def test_points_names_a_point_past_the_dvd_instead_of_planning_it(tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3901.4)
    monkeypatch.setattr(BLK, "every_pair", lambda root: [part_dvd_pair()])
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(tmp_path), "--points", "--list"])
    assert BLK.main() == 0
    out = capsys.readouterr().out
    assert "the point at DV 01:10:00.000 (+1.150 s) lies where the DVD has no frame" in out
    assert "01:10:00" not in "".join(l for l in out.splitlines(True) if l.lstrip()[:1].isdigit())


# A point before the DV's first frame (a seed point at DVD 1 s with an offset
# over 1 s) cannot be blinked: a blink asked for DV 0 shows the frames from
# DV 0 on. On the 1995-08-10 tape one sat 28 frames wrong for a month,
# skipped by --points, making a model step that kept every blink beside it
# from disputing it.
def start_point_pair():
    seed = {"secs": 1.0, "offset": 1.434}                                 # DV -0.434 s, never blinked
    blinked = [{"secs": 31.44, "offset": 0.5095, "saved_by": "blink_compare.sh, tape_point_01",
                "reviewed_at": "2026-09-27T01:33:37Z"},
               {"secs": 3000.0, "offset": 0.5095, "saved_by": "blink_compare.sh, tape_survey_02",
                "reviewed_at": "2026-09-27T01:34:13Z"}]
    new = {"left_file": "dvd.mpg", "right_file": "capture.dv", "offset_points": [seed] + blinked}
    old = {**new, "offset_points": [seed, blinked[-1]]}
    return BLK.Pair("pair", "tape", "w.json", "a.json", old, new, NTSC, 3000.0)


def test_a_point_before_the_first_dv_frame_is_named_not_skipped(monkeypatch, capsys):
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3100.0)
    pair = start_point_pair()
    assert all(r.dv_secs >= 0 for r in BLK.reachable_points(pair, 60))
    # Blinks at DV 0 and DV 1.9 s are beside it, not of it.
    beyond = BLK.unreachable_points(pair, 60, done=[0.0, 1.869])
    assert [round(r.dv_secs, 3) for r in beyond] == [-0.434]
    BLK.report_unreachable(pair, beyond)
    assert ("the point at DV -00:00:00.434 (+1.434 s) lies before the DV's first frame: it cannot be blinked"
            in capsys.readouterr().out)


def test_negative_times_are_shown_signed():
    assert CLS.hms(-0.434) == "-00:00:00.434"
    assert CLS.hms(3723.5) == "01:02:03.500"


def nudged_start_save(pair):
    # The walk's blink at DV 1 s, centred on the model's ramp (+1.392 s),
    # saved 26 frames nudged at DV 1.869 s.
    point = {"secs": 1.869 + 0.5095, "offset": 0.5095, "saved_by": "blink_compare.sh, tape_at_01"}
    return BLK.Save("", pair, point, 1.869, "2026-09-29T22:31:28Z", "tape_at_01", (), 1.392, 1.0 + 1.392)


def test_a_wrong_point_is_not_shielded_by_the_step_it_makes():
    pair = start_point_pair()
    save = nudged_start_save(pair)
    assert [p["secs"] for p in BLK.contradicted(save, pair.new)] == [1.0]
    # Once a blink has settled both ends, the step is a break, and the
    # point across it is the other scene's.
    settled = {**pair.new, "offset_points": [{**pair.new["offset_points"][0], "saved_by": "blink_compare.sh, x",
                                               "reviewed_at": "2026-09-29T00:00:00Z"}] + pair.new["offset_points"][1:]}
    assert BLK.contradicted(save._replace(pair=pair._replace(new=settled)), settled) == []


def test_a_recorded_break_shields_even_where_a_step_would_not():
    # The step at DV 100.0-100.2 is made by an unsettled point whose far end
    # a blink settled and agrees with the save -- the case a step alone does
    # not shield -- but the classifier recorded a break on the same span.
    old = model((0, 0.0), (1000, 0.0))
    before = {"secs": 100.0, "offset": 0.0}
    after = {"secs": 100.7, "offset": 0.5, "saved_by": "blink_compare.sh, x", "reviewed_at": "2026-09-29T00:00:00Z"}
    new = {**old, "offset_points": [{"secs": 0.0, "offset": 0.0}, before, after, {"secs": 1000.5, "offset": 0.5}]}
    pair = BLK.Pair("p", "t", "w", "a", old, new, NTSC, 1000.0)
    save = BLK.Save("x", pair, {"secs": 103.0, "offset": 0.5}, 102.5, "", "s", (), 0.4)   # nudged 3 frames
    assert BLK.steps(new, 1) == [(100.0, 100.2)]
    assert [p["secs"] for p in BLK.contradicted(save, new)] == [100.0]                  # step alone: disputed
    assert BLK.contradicted(save, new, [(100.0, 100.2)]) == []                          # recorded break: shielded


def test_a_walk_adds_no_check_of_a_point_no_blink_can_reach(tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(BLK, "dvd_seconds", lambda path: 3100.0)
    pair = start_point_pair()
    out = tmp_path / "walk"
    (out / "s").mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [(pair, 1, BLK.spot(pair, 1.0, 60), "s")], 60, {}, breaks={"tape": []})
    assert w.add_checks(0, {"aligned_at_secs": 1.869 + 0.5095, "offset": 0.5095}) == []
    assert len(w.plan) == 1
    assert "lies before the DV's first frame: no blink can check it" in capsys.readouterr().out


# A walk never offers a blink with nothing to judge in it: blank, it is made
# again at the nearest moment with picture within its range, or skipped.
def write_strip(folder, blank):
    from PIL import Image
    rng = np.random.default_rng(3)
    for side in ("frames_left", "frames_right"):
        os.makedirs(os.path.join(folder, side), exist_ok=True)
        for k in range(10):
            a = np.full((48, 64), 16, np.uint8) if blank else (rng.random((48, 64)) * 200 + 20).astype(np.uint8)
            Image.fromarray(a).save(os.path.join(folder, side, f"frame_{k:04d}.jpg"))
    open(os.path.join(folder, "index.html"), "w").write("<body></body>")


def test_blank_strips_are_recognised(tmp_path):
    write_strip(tmp_path / "blank", True)
    write_strip(tmp_path / "picture", False)
    assert BLK.strip_blank(str(tmp_path / "blank")) and not BLK.strip_blank(str(tmp_path / "picture"))


def test_a_blank_blink_moves_to_picture_or_is_skipped(tmp_path, monkeypatch, walk_worker):
    def fake_blink(pair, region, out_dir, frames):
        write_strip(out_dir, blank=region.dv_secs < 320.0)     # no picture before DV 320 s
        return SimpleNamespace(returncode=0, stdout="", stderr="")
    monkeypatch.setattr(BLK, "blink", fake_blink)
    monkeypatch.setattr(BLK, "dv_picture", lambda pair, t, frames: t >= 320.0)
    monkeypatch.setattr(BLK, "field_match", lambda pair, region: None)    # the made-up pair has no media to measure
    pair = spliced_pair()
    grid = BLK.spot(pair, 300.0, 30)._replace(start=0.0, end=600.0, note="every 10 min")
    point = BLK.spot(pair, 200.0, 30)._replace(note="archive point")          # start == end: cannot move
    out = tmp_path / "walk"
    out.mkdir()
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    plan = [(pair, 1, point, "t_point"), (pair, 2, grid, "t_grid")]
    w = BLK.Walk(str(out), plan, 30, {})
    import time
    worker = walk_worker(w)
    for _ in range(200):
        if (out / "t_point" / "blank.json").exists() and any(e[3].startswith("tape_moved_") for e in w.plan):
            break
        time.sleep(0.02)
    assert (out / "t_point" / "blank.json").exists() and not (out / "t_point" / "frames_left").exists()
    moved_entry = w.plan[1]
    assert moved_entry[3].startswith("tape_moved_") and moved_entry[2].dv_secs == 320.0
    assert moved_entry[2].note.startswith("every 10 min (moved from DV 00:05:00")
    assert not (out / "t_grid").exists() and moved_entry[3] in (out / "regions.tsv").read_text()
    assert w.first_open() == 1                                   # the blank point is skipped
    w.stop()                                                     # nothing written as its folder moves
    worker.join(timeout=10)
    # A later survey counts the blank point as covered.
    root = tmp_path
    (root / "blinks").mkdir()
    os.rename(out, root / "blinks" / "walk")
    (root / "blinks" / "walk" / "regions.tsv").write_text(
        BLK.REGIONS_HEADER + BLK.regions_row(pair, 1, point, "t_point", ""))
    assert BLK.blinked_moments(str(root))["tape"] == [pytest.approx(point.dv_secs, abs=1e-3)]


# A capture on its own is enough: most users have no second transfer of a
# tape, so the findings come from the DV alone, verdict "not compared", and
# a recapture is offered with its outcome unknown in advance.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
@pytest.mark.parametrize("target,size,rate,fps", [("ntsc-dv", "720x480", "30000/1001", 30000 / 1001),
                                                  ("pal-dv", "720x576", "25", 25.0)])
def test_a_capture_alone_is_enough_for_findings(tmp_path, monkeypatch, target, size, rate, fps):
    dv = tmp_path / "hi8_solo.dv"
    __import__("subprocess").run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"testsrc=size={size}:rate={rate}",
                                  "-t", "1", "-target", target, "-an", str(dv)], check=True)
    events = tmp_path / "events.json"
    line = {"type": "line", "start_secs": 10 / fps, "end_secs": 10 / fps, "start_frame": 10, "frame_count": 1,
            "rows": [100, 103], "field": "even", "peak_value": 30.0, "min_value": 5.0}
    top = dict(line, start_secs=20 / fps, end_secs=20 / fps, start_frame=20, rows=[0, 1], peak_value=40.0)
    events.write_text(json.dumps({"input": str(dv), "fps": fps, "scope": "full", "events": [line, top]}))
    root = tmp_path / "tree"
    monkeypatch.setattr(sys, "argv", ["build_dropout_findings.py", "--root", str(root), "--dv", str(dv),
                                      "--events", str(events)])
    assert REV.main() == 0
    head, rows = REV.read_findings(str(root / "hi8_solo" / "findings.tsv"))
    assert [(r["action"], r["verdict"]) for r in rows] == [("recapture", "not compared"), ("minor", "not compared")]
    still = root / "hi8_solo" / rows[0]["stills"].split(";")[0]
    assert still.exists() and still.stat().st_size > 0
    verdicts = json.loads((root / "hi8_solo" / "verdicts.json").read_text())
    assert verdicts["dvd"] is None and verdicts["alignment_points_added"] == []
    assert not (root / REV.ALIGNMENT_DIR).exists()                    # no DVD, no alignment to keep
    REV.write_plan(str(root))
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "whether it helps cannot be known in advance" in plan and "Step 0" not in plan


# A rebuild lends the last build's donor result, and its stills, to an event
# nothing it rests on has changed for -- the event, the DV and donor files,
# the frame shown, the code, what the judge proposed -- rather than finding
# the moment in the donor and scanning it again. A donor replaced at its path
# is another file, and is examined afresh.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_a_rebuild_lends_the_donor_result_nothing_it_rests_on_has_changed_for(tmp_path, monkeypatch, capsys):
    import subprocess
    dv, donor = tmp_path / "hi8_twice.dv", tmp_path / "hi8_twice_donor.dv"
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=720x480:rate=30000/1001", "-t", "4",
                    "-target", "ntsc-dv", "-an", str(dv)], check=True)
    # A second playback of the same pictures: the same frames, not the same
    # bits. An exact copy would be one playback seen twice, no evidence.
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=720x480:rate=30000/1001", "-t", "4",
                    "-vf", "noise=alls=2:allf=t", "-target", "ntsc-dv", "-an", str(donor)], check=True)
    events = tmp_path / "events.json"
    line = {"type": "line", "start_secs": 75 / NTSC, "end_secs": 75 / NTSC, "start_frame": 75, "frame_count": 1,
            "rows": [100, 103], "field": "even", "peak_value": 30.0, "min_value": 5.0}
    events.write_text(json.dumps({"input": str(dv), "fps": NTSC, "scope": "full", "events": [line]}))
    root = tmp_path / "tree"
    searched, real = [], REV.donor_check
    monkeypatch.setattr(REV, "donor_check", lambda *a, **k: searched.append(1) or real(*a, **k))

    def build():
        monkeypatch.setattr(sys, "argv", ["build_dropout_findings.py", "--root", str(root), "--dv", str(dv),
                                          "--events", str(events), "--donor", str(donor)])
        assert REV.main() == 0
        _, rows = REV.read_findings(str(root / "hi8_twice" / "findings.tsv"))
        return rows[0], capsys.readouterr().out
    first, _ = build()
    assert len(searched) == 1 and first["action"] == "splice" and "_donor.png" in first["stills"]
    again, out = build()
    assert len(searched) == 1 and "1 lent by the last build" in out
    shown = ("action", "donor", "donor_file", "donor_time", "stills")
    assert {k: again[k] for k in shown} == {k: first[k] for k in shown}
    assert all((root / "hi8_twice" / p).stat().st_size > 0 for p in again["stills"].split(";"))
    os.utime(donor)                                                  # replaced at its path
    _, out = build()
    assert len(searched) == 2 and "lent by the last build" not in out


def test_without_a_dvd_the_recapture_is_offered_with_its_source_unknown(tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(CLS.dd, "probe_dimensions", lambda path: (720, 480))
    args = SimpleNamespace(bands=10, stills=None, tile_width=540, worklist=str(tmp_path / "findings.tsv"),
                           alignment_out=None, json=str(tmp_path / "verdicts.json"), events="events.json")
    events = [{"type": "blank", "start_secs": 5.0, "end_secs": 5.1, "frame_count": 3, "peak_value": 12.0},
              {"type": "line", "start_secs": 7.0, "end_secs": 7.0, "frame_count": 1, "rows": [0, 1],
               "field": "odd", "peak_value": 50.0}]
    assert CLS.judge_without_dvd(args, {"fps": NTSC}, events, "capture.dv") == 0
    rows = (tmp_path / "findings.tsv").read_text().splitlines()
    table = [dict(zip(rows[2].split("\t"), r.split("\t"))) for r in rows[3:]]
    assert [(r["action"], r["type"]) for r in table] == [("recapture", "blank"), ("minor", "line")]
    assert all(r["verdict"] == CLS.NOT_COMPARED and r["dvd_time"] == "" for r in table)
    assert "source unknown -- a recapture may or may not be clean here" in capsys.readouterr().out
    assert json.loads((tmp_path / "verdicts.json").read_text())["dvd"] is None


# A proposal from the DVD comparison is where to blink, never an offset to
# take: it stays open until a blink measures or confirms the alignment at
# its moment, and the blink tool offers it at the offset it proposes.
def proposals_pair(tmp_path, *points):
    root, working, _ = blink_pair(tmp_path)
    manifest = root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json"
    data = json.loads(manifest.read_text())
    data["points"] = [{"point": p, "event": n, "which": "before"} for n, p in enumerate(points, 1)]
    manifest.write_text(json.dumps(data))
    return root, working


def test_a_proposal_is_open_until_a_blink_settles_it(tmp_path):
    proposed = {"secs": 301.1, "offset": 1.1}
    root, working = proposals_pair(tmp_path, proposed)
    (pair,) = pairs_of(root)
    assert REV.undecided_proposals(str(root), str(working)) == 1
    assert [(round(r.dv_secs, 3), r.new_offset) for r in BLK.proposal_spots(str(root), pair, 60)] == [(300.0, 1.1)]
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": 301.12, "offset": 1.1333, "saved_by": "blink_compare.sh, p_01",
                                   "reviewed_at": "2026-09-28T10:00:00Z"})           # the blink, a frame on
    working.write_text(json.dumps(model))
    (pair,) = pairs_of(root)
    assert REV.undecided_proposals(str(root), str(working)) == 0 and BLK.proposal_spots(str(root), pair, 60) == []
    review = root / REV.ALIGNMENT_DIR / "pair.review"
    assert REV._carry_pending_points(str(review), str(tmp_path / "building"), str(working), []) == []


# Inside a recording break the DV has no picture: its frames match the DVD's
# at any offset, so a point proposed there measures nothing, and it is set
# aside -- not counted, not offered to a blink walk. One outside stays open.
def test_a_point_proposed_inside_a_recording_break_is_set_aside(tmp_path):
    root, working = proposals_pair(tmp_path, {"secs": 51.0, "offset": 1.0}, {"secs": 61.0, "offset": 1.0})  # DV 50, 60
    manifest = root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json"
    manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), dv="/x/capture.dv")))
    assert len(REV.open_proposals(str(root), str(working)).open) == 2
    (root / "capture").mkdir()
    (root / "capture" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_between_flat": 50, "dv_last_good": round(49.0 * NTSC), "dv_first_good": round(51.0 * NTSC)}}]}))
    props = REV.open_proposals(str(root), str(working))
    assert [round(p["dv"]) for p in props.open] == [60] and [round(p["dv"]) for p in props.blank] == [50]
    assert REV.undecided_proposals(str(root), str(working)) == 1


# What a point still to blink can change runs from the alignment point before
# it to the one after, widened by the judge's reach: every finding there may
# be judged again.
def test_a_proposed_point_can_change_the_stretch_between_its_neighbours(tmp_path):
    root, working = proposals_pair(tmp_path, {"secs": 301.1, "offset": 1.1})                    # DV 300
    manifest = root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json"
    manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), dv="/x/capture.dv")))
    model = json.loads(working.read_text())
    model["offset_points"] = [{"secs": 201.0, "offset": 1.0}, {"secs": 501.0, "offset": 1.0}]  # DV 200, 500
    working.write_text(json.dumps(model))
    assert REV.proposal_stretches(str(root)) == {"capture": [(200.0 - CLS.REUSE_REACH, 500.0 + CLS.REUSE_REACH)]}


def test_a_proposal_accepted_from_a_still_is_not_settled(tmp_path):
    # The older review took offsets from stills; only a blink settles one.
    proposed = {"secs": 301.1, "offset": 1.1}
    root, working = proposals_pair(tmp_path, proposed)
    model = json.loads(working.read_text())
    model["offset_points"].append(dict(proposed, reviewed_at="2026-09-20T10:00:00Z", reviewed_by="dropout_review, eog"))
    working.write_text(json.dumps(model))
    assert REV.undecided_proposals(str(root), str(working)) == 1


def test_a_survey_includes_the_open_proposals(tmp_path, monkeypatch, capsys):
    root, working = proposals_pair(tmp_path, {"secs": 451.1, "offset": 1.1})
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs_of(root))
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--survey", "10", "--list"])
    assert BLK.main() == 0
    out = capsys.readouterr().out
    assert "1 at proposals" in out
    assert "DV 00:07:30.000  offset +1.100 s  -- proposed: before anchor of a break, event #1" in out


def test_blink_align_takes_one_mode_at_a_time(tmp_path, monkeypatch):
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(tmp_path), "--survey", "10", "--proposals"])
    with pytest.raises(SystemExit) as stop:
        BLK.main()
    assert stop.value.code == 2


def test_a_moment_ticked_misaligned_is_blinked_before_it_is_decided(tmp_path):
    root = gui_tree(tmp_path)
    GUI.save(str(root), "a  00:20:00.000  line rows 10-12 (1 frame(s))", ["ignore", "misaligned"], "rows differ")
    pair = BLK.Pair("pair", "hi8_a", str(tmp_path / "w.json"), str(tmp_path / "a.json"),
                    model((0, 1.0), (5000, 1.0)), model((0, 1.0), (5000, 1.0)), NTSC, 5000.0)
    spots = BLK.decided_spots(str(root), pair, 60)
    assert [round(r.dv_secs, 3) for r, _ in spots] == [1200.0]
    assert spots[0][0].note.startswith("decided misaligned: line rows 10-12")


# The judge's alignment check says which sides held: with the DVD unreadable
# after the event it is "ok" on the side before alone, and says so.
def test_the_alignment_check_names_the_sides_that_held(monkeypatch):
    picture = lambda s: [float((i * 7919 + round(s) * 104729) % 251) for i in range(64)]
    unreadable_after = []

    def thumbnail(path, secs, is_dv, fps):
        if is_dv:
            return picture(secs)
        return None if unreadable_after and secs > 101.5 else picture(secs - 1.0)   # the DVD 1 s later
    monkeypatch.setattr(CLS, "thumbnail", thumbnail)
    status, note, held = CLS.alignment_check("dv", "dvd", 100.0, 101.0, NTSC, 0.5)
    assert (status, held) == ("ok", ("before", "after")) and "both sides" in note
    unreadable_after.append(True)
    status, note, held = CLS.alignment_check("dv", "dvd", 100.0, 101.0, NTSC, 0.5)
    assert (status, held) == ("ok", ("before",)) and "before only" in note


# --list prints each blink a mode would make; a walk, which shows each in the
# browser, prints only how many on how many tapes.
def test_a_walk_prints_its_count_not_its_list(tmp_path, monkeypatch, capsys):
    root = gui_tree(tmp_path)
    GUI.save(str(root), "a  00:10:00.000  line rows 10-12 (1 frame(s))", ["recapture"], "")
    flat = model((0, 1.0), (5000, 1.0))
    pair = BLK.Pair("pair", "hi8_a", str(tmp_path / "w.json"), str(tmp_path / "a.json"), flat, flat, NTSC, 5000.0)
    monkeypatch.setattr(BLK, "every_pair", lambda root: [pair])
    monkeypatch.setattr(BLK, "covered_moments", lambda root, pairs, downloads, exclude="": {})
    monkeypatch.setattr(BLK, "walk", lambda out, plan, args, items: 0)
    for flags, listed in ((["--list"], True), (["--walk"], False)):
        monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--repairs", *flags])
        assert BLK.main() == 0
        out = capsys.readouterr().out
        assert ("1. DV 00:10:00.000" in out) == listed, out
    assert "1 blink(s) to make on 1 tape(s)" in out


# A decided splice or recapture is blinked only where nothing vouches for
# the DVD frame its decision rests on: the judge's picture check recorded as
# holding on both sides, off any step of the model, does; "ok" alone does
# not -- one side checked alone is "ok" too, and so is an anchor's or a
# blink's -- nor does a check not recorded, or a step across a break. A
# moment ticked misaligned is blinked whatever the check said. The plan's
# count is the walk's: these, less the moments a blink already covers.
def test_a_decided_finding_is_blinked_only_where_nothing_vouches_for_its_dvd_frame(tmp_path, monkeypatch):
    root = gui_tree(tmp_path)
    recapture, other = "a  00:10:00.000  line rows 10-12 (1 frame(s))", "a  00:20:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), recapture, ["recapture"], "")
    GUI.save(str(root), other, ["ignore", "misaligned"], "rows differ")
    flat = model((0, 1.0), (5000, 1.0))
    pair = BLK.Pair("pair", "hi8_a", str(tmp_path / "w.json"), str(tmp_path / "a.json"), flat, flat, NTSC, 5000.0)

    def checks(*held):
        (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"results": [
            dict({"index": frame, "start_frame": frame, "alignment": "ok"}, **({} if h is None else {"alignment_held": h}))
            for frame, h in zip((17982, 35964), held)]}))
    spots = lambda p: [key for _, key in BLK.decided_spots(str(root), p, 60)]
    assert spots(pair) == [recapture, other]                          # no verdicts
    checks(None, None)                                                # judged before the sides were recorded
    assert spots(pair) == [recapture, other]
    checks(["before", "after"], ["before", "after"])
    assert spots(pair) == [other]
    checks(["before"], ["before", "after"])                           # "ok (strong, before only)"
    assert spots(pair) == [recapture, other]
    checks(["before", "after"], ["before", "after"])
    stepped = model((0, 1.0), (590, 1.0), (610, 2.0), (5000, 2.0))    # a break's step around DV 600
    assert BLK.steps(stepped, BLK._sign(stepped)) == [(589.0, 608.0)]
    assert spots(pair._replace(new=stepped)) == [recapture, other]
    monkeypatch.setattr(BLK, "every_pair", lambda root: [pair])
    monkeypatch.setattr(BLK, "covered_moments", lambda root, pairs, downloads: {})
    assert BLK.repairs_to_blink(str(root)) == 1
    monkeypatch.setattr(BLK, "covered_moments", lambda root, pairs, downloads: {"hi8_a": [1200.4]})
    assert BLK.repairs_to_blink(str(root)) == 0


def test_a_blink_reading_in_the_working_alignment_covers_its_interval(tmp_path, monkeypatch, capsys):
    # The readings carried over from another tree have no blink folder here;
    # the working alignment's own record of them is what covers the survey.
    root, working, _ = blink_pair(tmp_path)
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs_of(root))
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--survey", "10", "--list"])
    import re
    grid = lambda out: [l for l in out.splitlines() if "every 10 min" in l]
    assert BLK.main() == 0
    before = grid(capsys.readouterr().out)
    assert before
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": 421.0, "offset": 1.0, "saved_by": "blink_compare.sh, earlier tree",
                                   "reviewed_at": "2026-09-27T10:00:00Z"})           # DV 420, in 0-10 min
    working.write_text(json.dumps(model))
    assert BLK.main() == 0
    after = grid(capsys.readouterr().out)
    assert after != before and len(after) <= len(before)              # the reading's gap is covered by it


def test_points_lists_a_working_point_no_blink_has_checked(tmp_path, monkeypatch, capsys):
    # The build falls back to the archive while the working file holds such a
    # point; blinking it is what clears that, so the blink tool must see it.
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": 601.0, "offset": 1.05})           # no provenance, no review
    working.write_text(json.dumps(model))
    (root / "capture").mkdir()
    (root / "capture" / "verdicts.json").write_text(json.dumps({"alignment": str(archive),
                                                                "archive_alignment": str(archive)}))
    pairs = BLK.every_pair(str(root), standard=lambda path: (NTSC, 2000.0))
    assert any(q["secs"] == 601.0 for q in pairs[0].new["offset_points"])           # the working file
    assert 601.0 - 1.05 in [round(r.dv_secs, 2) for r in BLK.point_spots(pairs[0], 60)]
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs)
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--points", "--list"])
    assert BLK.main() == 0
    assert "DV 00:09:59.950" in capsys.readouterr().out


def test_a_blink_near_a_proposal_answers_it_unless_a_break_is_between(tmp_path, monkeypatch, capsys):
    # A reading within PROPOSAL_REACH measured the alignment there -- unless a
    # recording break lies between, where the offset steps. The plan and the
    # blink queue use the one rule.
    root, working = proposals_pair(tmp_path, {"secs": 451.1, "offset": 1.1})
    manifest = root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json"
    manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), dv="/x/capture.dv")))
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": 456.0, "offset": 1.2, "saved_by": "blink_compare.sh, nearby",
                                   "reviewed_at": "2026-09-28T10:00:00Z"})           # DV 454.8, 4.8 s later
    working.write_text(json.dumps(model))
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs_of(root))

    def listed(mode):
        monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), *mode, "--list"])
        assert BLK.main() == 0
        return "proposed: before anchor of a break, event #1" in capsys.readouterr().out
    assert REV.undecided_proposals(str(root), str(working)) == 0
    assert not listed(["--proposals"]) and not listed(["--survey", "10"])
    # A recording break between the two: the reading is the other scene's.
    (root / "capture").mkdir()
    (root / "capture" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_between_flat": 5, "dv_last_good": round(452.0 * NTSC), "dv_first_good": round(453.0 * NTSC)}}]}))
    assert REV.undecided_proposals(str(root), str(working)) == 1
    assert listed(["--proposals"]) and listed(["--survey", "10"])


@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_a_pal_still_magnifies_rows_below_480(tmp_path):
    dv = tmp_path / "pal.dv"
    __import__("subprocess").run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=720x576:rate=25",
                                  "-t", "0.4", "-target", "pal-dv", "-an", str(dv)], check=True)
    assert CLS.gray_frame(str(dv), True, 3, 0.0, 0.0, 25.0).shape == (576, 720)
    r0, r1, y0, h, mag = CLS.rows_crop((500, 503), 576)
    assert (r0, r1) == (500, 503) and y0 <= 500 and 503 < y0 + h <= 576
    assert CLS.rows_crop((470, 479), 480)[2:4] == (432, 48)                  # NTSC as before


def test_a_blinked_proposal_waiting_to_be_installed_is_sent_to_install(tmp_path, monkeypatch, capsys):
    # The blink queue leaves a proposal out once a walk has saved it; the
    # plan must agree, and send the reviewer to --install, not to a walk with
    # nothing in it.
    root, working = proposals_pair(tmp_path, {"secs": 451.1, "offset": 1.1})
    assert REV.pending_alignment_points(str(root)) == REV.AlignmentWork(1, 0, 0)
    folder = root / "blinks" / "w" / "p"
    folder.mkdir(parents=True)
    (folder / "pending_offset_a.json").write_text(json.dumps({
        "aligned_by": "blink_compare.sh", "left_file": "dvd.mpg", "right_file": "capture.dv",
        "aligned_at_secs": 451.1, "offset": 1.1333}))
    assert REV.pending_alignment_points(str(root)) == REV.AlignmentWork(0, 0, 1)
    assert REV.undecided_proposals(str(root), str(working)) == 0
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [])
    monkeypatch.setattr(REV, "write_recapture_plan", lambda *a, **k: None)
    REV.write_plan(str(root))
    plan = (root / "REVIEW_PLAN.md").read_text()
    assert "## Step 0 -- Install the 1 blinked proposal(s)" in plan
    assert " --install" in plan.split("## Tapes")[0] and "--proposals --walk" not in plan
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs_of(root))
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--proposals", "--list"])
    assert BLK.main() == 0
    assert "every proposal has been blinked" in capsys.readouterr().out


def test_a_tape_with_no_dvd_does_not_stop_the_plan(tmp_path):
    # Its verdicts.json records no alignment (null); the plan reads every
    # tape's verdicts to find the pairs' archives and the tapes due a rebuild.
    root, working, _ = blink_pair(tmp_path)
    (root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json").unlink()      # found through the verdicts
    (root / "hi8_solo").mkdir()
    (root / "hi8_solo" / "verdicts.json").write_text(json.dumps({"dv": "hi8_solo.dv", "dvd": None, "alignment": None,
                                                                "results": []}))
    assert REV.archive_alignment_for(str(root), str(working)) == ""
    assert REV.pending_alignment_points(str(root)) == REV.AlignmentWork(0, 0, 0)
    assert REV.tapes_due_rebuild(str(root)) == []
    REV.write_plan(str(root))
    assert (root / "REVIEW_PLAN.md").exists()


def test_a_proposal_blink_may_move_within_reach_and_keeps_its_offset():
    pair = spliced_pair()
    region = BLK.Region(440.0, 460.0, 450.0, 451.1, 1.1, 1.15, NTSC, 60, "proposed: a defect both carry, event #3")
    there = BLK.moved(pair, region, 455.0, "too still there")
    assert there.new_offset == 1.1 and there.left_secs == pytest.approx(456.1)
    assert there.note == "proposed: a defect both carry, event #3 (moved from DV 00:07:30.000: too still there)"


def test_saving_a_blink_again_withdraws_what_the_earlier_save_put_next(tmp_path):
    pair = spliced_pair()
    out = tmp_path / "walk"
    first = (pair, 1, BLK.spot(pair, 1200.0, 30), "t_survey_01")
    (out / first[3]).mkdir(parents=True)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    w = BLK.Walk(str(out), [first], 30, {}, readings={"tape": [(600.0, 1.15)]}, breaks={"tape": []})
    w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "a", "aligned_at_secs": 1201.35, "offset": 1.35})
    assert len(w.plan) == 2 and w.plan[1][3].startswith("tape_bisect_")      # 6 frames from 600 s: a jump
    (out / w.plan[1][3]).mkdir()
    # Saved again at the same offset as its neighbour: no jump, nothing to bisect.
    w.save(0, {"aligned_by": "blink_compare.sh", "aligned_at": "b", "aligned_at_secs": 1201.15, "offset": 1.15})
    assert [e[3] for e in w.plan] == ["t_survey_01"]
    assert w.readings["tape"] == [(600.0, 1.15), (1200.0, 1.15)]
    assert len(list((out / "t_survey_01").glob("pending_offset_*"))) == 2


def test_the_walk_ends_with_one_rebuild_command_for_every_tape_due(monkeypatch):
    monkeypatch.setattr(BLK.rev, "tapes_due_rebuild", lambda root: [("hi8_a", 2), ("hi8_b c", 1)])
    text = BLK.rebuild_summary("/tree")
    assert "2 tape(s) were judged with an alignment the blinks have since changed" in text
    assert "no detection scan" in text and text.rstrip().endswith("examples/build_hi8_dropout_findings.sh hi8_a 'hi8_b c'")
    monkeypatch.setattr(BLK.rev, "tapes_due_rebuild", lambda root: [])
    assert BLK.rebuild_summary("/tree") == ""


def test_a_blink_across_an_alignment_step_does_not_answer_a_proposal(tmp_path):
    # The working alignment steps from DV 50 to 51 s (a break it already
    # knows): a reading after the step is the other scene's offset.
    root, working = proposals_pair(tmp_path, {"secs": 51.0, "offset": 1.0})            # DV 50, before the step
    model = json.loads(working.read_text())
    model["offset_points"] += [{"secs": 51.0, "offset": 1.0}, {"secs": 52.5, "offset": 1.5},
                               {"secs": 55.5, "offset": 1.5, "saved_by": "blink_compare.sh, after",
                                "reviewed_at": "2026-09-28T10:00:00Z"}]                # DV 54, a blink after it
    model["offset_points"].sort(key=lambda p: p["secs"])
    working.write_text(json.dumps(model))
    assert (50.0, 51.0) in REV.alignment_steps(model, 1)
    assert REV.undecided_proposals(str(root), str(working)) == 1
    (pair,) = pairs_of(root)
    region = BLK.proposal_spots(str(root), pair, 60)[0]
    assert region.end <= 50.0                                            # it may not move past the step either
    model["offset_points"].append({"secs": 49.0, "offset": 1.0, "saved_by": "blink_compare.sh, before",
                                   "reviewed_at": "2026-09-28T10:00:00Z"})           # DV 48, the same side
    working.write_text(json.dumps(model))
    assert REV.undecided_proposals(str(root), str(working)) == 0


def test_only_the_last_save_of_a_blink_is_installed(tmp_path):
    # Two saves from one blink folder -- saved again after a correction --
    # whatever left-file time each recorded: the later is the blink's answer.
    root, working, _ = blink_pair(tmp_path)
    first = blink_download(root, tmp_path / "alignment.json", 400.0 + 1.1, 1.1, at="2026-09-28T10:00:00Z")
    second = blink_download(root, tmp_path / "alignment (1).json", 402.5 + 1.2, 1.2, at="2026-09-28T10:01:00Z")
    saves, complaints = BLK.blink_saves(str(root), [first, second], pairs_of(root))
    assert complaints == [] and len(saves) == 1
    assert saves[0].point["offset"] == 1.2 and saves[0].superseded == (first,)
    BLK.import_saves(str(root), [first, second], pairs_of(root))
    points = [(p["secs"], p["offset"]) for p in json.loads(working.read_text())["offset_points"]]
    assert (403.7, 1.2) in points and not any(abs(s - 401.1) < 0.01 for s, _ in points)


def test_a_blink_saved_again_elsewhere_no_longer_answers_the_proposal(tmp_path):
    # Saved at the proposal, then saved again 20 s away: installing keeps the
    # later save only, so the earlier must not count as an answer before it
    # either -- the counts are the same before and after installation.
    root, working = proposals_pair(tmp_path, {"secs": 451.1, "offset": 1.1})
    folder = root / "blinks" / "w" / "p"
    folder.mkdir(parents=True)
    (root / "blinks" / "w" / "regions.tsv").write_text(
        BLK.REGIONS_HEADER + "capture\tpair\t1\t450.000\t451.100\t1.100000\t1.000000\t0.00\t450.000\t450.000\tp\t\n")
    for stamp, secs in (("2026-09-28T10:00:00Z", 451.1), ("2026-09-28T10:05:00Z", 471.1)):
        (folder / f"pending_offset_{stamp.replace(':', '-')}.json").write_text(json.dumps({
            "aligned_by": "blink_compare.sh", "survey_dir": str(folder), "left_file": "dvd.mpg",
            "right_file": "capture.dv", "aligned_at_secs": secs, "offset": 1.1, "aligned_at": stamp}))
    before = REV.open_proposals(str(root), str(working))
    assert (len(before.open), len(before.installable)) == (1, 0)
    assert REV.pending_readings(str(root), "dvd.mpg", "capture.dv") == [(471.1, 1.1)]
    (pair,) = pairs_of(root)
    assert [round(t, 1) for t, _ in BLK.verified_readings(str(root), pair) if 400 < t < 500] == [470.0]
    BLK.import_saves(str(root), BLK.pending_saves(str(root)), pairs_of(root))
    after = REV.open_proposals(str(root), str(working))
    assert (len(after.open), len(after.installable)) == (1, 0)


def test_writing_the_plans_ends_with_what_to_do_next(tmp_path, monkeypatch):
    for tape, dvd in (("hi8_a", "a.mpg"), ("hi8_b", None)):
        (tmp_path / tape).mkdir()
        (tmp_path / tape / "verdicts.json").write_text(json.dumps({"dvd": dvd}))
    rows = [{"tape": "hi8_a", "action": "recapture", "dv_time": "00:01:00.000", "type": "line", "rows": "1-2",
             "frames": "1"},
            {"tape": "hi8_a", "action": "repair", "dv_time": "00:02:00.000", "type": "line", "rows": "1-2",
             "frames": "1"},
            {"tape": "hi8_b", "action": "recapture", "dv_time": "00:03:00.000", "type": "line", "rows": "1-2",
             "frames": "1"},
            {"tape": "hi8_a", "action": "minor", "dv_time": "00:04:00.000", "type": "line", "rows": "0-1",
             "frames": "1"}]
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    decided = {REV.item_key(rows[0]): REV.Decision(("recapture",), ""),
               REV.item_key(rows[1]): REV.Decision(("repair",), ""),
               REV.item_key(rows[2]): REV.Decision(("recapture",), "")}
    monkeypatch.setattr(REV, "plan_decisions", lambda path: decided)
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(2, 0, 1))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [("hi8_a", 3)])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    # How many decided findings to blink is blink_align's count, the one
    # its --repairs walk makes.
    blinker = SimpleNamespace(survey_to_blink=lambda root: {}, repairs_to_blink=lambda root: 1, misaligned_to_blink=lambda root: 0, saves_waiting=lambda root: 1, changes_to_blink=lambda root: 0)
    monkeypatch.setitem(sys.modules, "blink_align", blinker)
    text = "\n".join(REV.next_steps(str(tmp_path)))
    assert "Summary: 2 tapes, 1 of them with a DVD transfer to compare against. 3 findings propose an action; " \
           "3 decided so far." in text
    # Waiting saves first: they change the alignment the later blinks use.
    order = ["--install", "--proposals --walk", "build_hi8_dropout_findings.sh hi8_a", "--repairs --walk"]
    assert [text.index(o) for o in order] == sorted(text.index(o) for o in order)
    assert "Blink the 1 decided finding(s) to be spliced or recaptured" in text and "Decide the" not in text
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    blinker.saves_waiting = lambda root: 0
    blinker.repairs_to_blink = lambda root: 0
    assert REV.next_steps(str(tmp_path))[-1].startswith("Nothing waits:")


def test_a_step_that_holds_a_recorded_break_ends_where_the_break_does(tmp_path):
    # The points either side of a break can lie seconds beyond it: the step
    # runs 50-56 s, the break 50-51 s. A proposal at 51.5 s is the same scene
    # as the point at 56 s, and a reading there answers it.
    root, working = proposals_pair(tmp_path, {"secs": 51.5 + 1.5, "offset": 1.5})         # DV 51.5
    manifest = root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json"
    manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), dv="/x/capture.dv")))
    model = json.loads(working.read_text())
    model["offset_points"] += [{"secs": 51.0, "offset": 1.0},
                               {"secs": 57.5, "offset": 1.5, "saved_by": "blink_compare.sh, after",
                                "reviewed_at": "2026-09-28T10:00:00Z"}]                 # DV 56
    model["offset_points"].sort(key=lambda p: p["secs"])
    working.write_text(json.dumps(model))
    assert REV.undecided_proposals(str(root), str(working)) == 1                       # no break recorded: the step blocks
    (root / "capture").mkdir()
    (root / "capture" / "verdicts.json").write_text(json.dumps({"results": [{"break": {
        "dv_between_flat": 5, "dv_last_good": round(50.0 * NTSC), "dv_first_good": round(51.0 * NTSC)}}]}))
    assert REV.undecided_proposals(str(root), str(working)) == 0


def test_misaligned_alone_does_not_decide_an_item(tmp_path, monkeypatch):
    # A nudged blink ticks misaligned and notes itself on the item; what is
    # to be done about the defect is still undecided.
    (tmp_path / "hi8_a").mkdir()
    (tmp_path / "hi8_a" / "verdicts.json").write_text(json.dumps({"dvd": "a.mpg"}))
    row = {"tape": "hi8_a", "action": "recapture", "dv_time": "00:01:00.000", "type": "line", "rows": "1-2",
           "frames": "1"}
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [row])
    monkeypatch.setattr(REV, "plan_decisions", lambda path: {REV.item_key(row): REV.Decision(
        ("misaligned",), "blink 2026-09-28: the DVD frame was +2 frame(s) off; the alignment is corrected, "
                         "rebuild the tape and look again.")})
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(survey_to_blink=lambda root: {}, repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0, saves_waiting=lambda root: 0))
    text = "\n".join(REV.next_steps(str(tmp_path)))
    assert "1 findings propose an action; 0 decided so far" in text and "Decide the 1 finding(s) still undecided" in text
    assert "Nothing waits" not in text


# With alignment points to blink, the steps say what follows them: the plans
# A tape whose survey is not complete is surveyed first: the survey holds
# its proposal and point blinks, so those are not steps of their own then.
def test_an_incomplete_survey_is_the_first_alignment_step(tmp_path, monkeypatch):
    (tmp_path / "hi8_a").mkdir()
    (tmp_path / "hi8_a" / "verdicts.json").write_text(json.dumps({"dvd": "a.mpg"}))
    rows = [{"tape": "hi8_a", "action": "repair", "dv_time": "00:01:00.000", "type": "line", "rows": "1-2",
             "frames": "1"}]
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    monkeypatch.setattr(REV, "plan_decisions", lambda path: {})
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(2, 3, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    blinker = SimpleNamespace(survey_to_blink=lambda root: {"hi8_a": 43, "hi8_b": 2},
                              repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0, saves_waiting=lambda root: 0)
    monkeypatch.setitem(sys.modules, "blink_align", blinker)
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "Survey the alignment: 45 blink(s) on 2 tape(s) (hi8_a 43, hi8_b 2)" in text
    assert f"at most {REV.SURVEY_MINUTES:g} minutes apart" in text and "--survey --walk" in text
    assert "--proposals --walk" not in text and "--points --walk" not in text
    assert text.index("--survey --walk") < text.index("Decide the 1 finding(s)")
    # A survey alone can correct the alignment too: the plans are written
    # again, naming the tapes to rebuild, before anything is decided.
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert text.index("--survey --walk") < text.index("--write-plans") < text.index("Decide the 1 finding(s)")
    # Once every survey is complete, open proposals and points are steps again.
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(2, 3, 0))
    blinker.survey_to_blink = lambda root: {}
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "Survey the alignment" not in text and "--proposals --walk" in text and "--points --walk" in text


# What the build counts is what --survey would blink: its final filter
# leaves out a moment a blink has measured, but not a proposal, which is
# settled by its own rule.
def test_the_survey_count_is_what_the_survey_lists(tmp_path, monkeypatch, capsys):
    root, working, _ = blink_pair(tmp_path)
    (pair,) = pairs_of(root)
    monkeypatch.setattr(BLK, "every_pair", lambda root, *a, **k: [pair])
    monkeypatch.setattr(BLK, "covered_moments", lambda *a, **k: {pair.tape: [300.0]})
    monkeypatch.setattr(BLK, "marked_moments", lambda *a, **k: {})
    spots = [("after", BLK.spot(pair, 300.4, 60)), ("proposal", BLK.spot(pair, 300.2, 60)),
             ("survey", BLK.spot(pair, 700.0, 60))]
    monkeypatch.setattr(BLK, "survey_for", lambda *a: (list(spots), []))
    assert BLK.survey_to_blink(str(root)) == {pair.tape: 2}
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--survey", "--list"])
    assert BLK.main() == 0
    out = capsys.readouterr().out
    assert "1 moment(s) a blink has already measured are left out" in out and "2 blink(s) to make" in out
    # Every blink measured: the count is empty, and the step goes.
    monkeypatch.setattr(BLK, "survey_for", lambda *a: ([spots[0]], []))
    assert BLK.survey_to_blink(str(root)) == {}


def test_a_survey_is_every_three_minutes_unless_asked_otherwise(tmp_path, monkeypatch):
    assert REV.SURVEY_MINUTES == 3.0
    monkeypatch.setattr(BLK, "every_pair", lambda root, *a, **k: [SimpleNamespace(tape="t", name="t")])
    monkeypatch.setattr(BLK, "covered_moments", lambda *a, **k: {})
    monkeypatch.setattr(BLK, "marked_moments", lambda *a, **k: {})
    asked = []
    monkeypatch.setattr(BLK, "survey_for", lambda root, pair, minutes, *a: (asked.append(minutes), ([], []))[1])
    for argv in (["--survey"], ["--survey", "5"]):
        monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(tmp_path), *argv, "--list"])
        BLK.main()
    assert asked == [3.0, 5.0]
    assert BLK.survey_to_blink(str(tmp_path)) == {} and asked[-1] == 3.0      # the count asks at 3 too


# written again name the tapes the blinks corrected, to rebuild before the
# findings where those points can move the alignment are decided; the rest
# can be decided at once.
def test_findings_near_a_point_to_blink_wait_for_the_rebuild(tmp_path, monkeypatch):
    (tmp_path / "hi8_a").mkdir()
    (tmp_path / "hi8_a" / "verdicts.json").write_text(json.dumps({"dvd": "a.mpg"}))
    rows = [{"tape": "hi8_a", "action": "repair", "dv_time": t, "type": "line", "rows": "1-2", "frames": "1"}
            for t in ("00:01:00.000", "00:01:10.000", "00:03:20.000")]
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    monkeypatch.setattr(REV, "plan_decisions", lambda path: {})
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(1, 0, 0))
    monkeypatch.setattr(REV, "proposal_stretches", lambda root: {"hi8_a": [(45.0, 85.0)]})
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(survey_to_blink=lambda root: {}, repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0,
                                                                    saves_waiting=lambda root: 0))
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "2 of them, on 1 tape(s), lie where an alignment point still to blink can move the alignment" in text
    assert "The other 1 can be decided now" in text
    assert text.index("--proposals --walk") < text.index("--write-plans") < text.index("Decide the 3 finding(s)")
    # Once the blinks are saved, the rebuild itself is the step.
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [("hi8_a", "pair")])
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "Rebuild the 1 tape(s) whose alignment the blinks corrected" in text and "--write-plans" not in text


# A repair is made on the DV's own frame: the summary does not ask for it to
# be blinked, and asks instead for the repair previews to be looked at
# beside the damaged frames -- before anything is recaptured or spliced --
# until each has a verdict in the previews beside the tree, on the fill it
# shows and the pictures of the tape's capture as it is now, or was left
# out of them, its frames unreadable -- while the finding is on the same
# frames and its tape's capture the same file. The overscan is not among
# them, unless decided repair.
def test_repairs_are_previewed_not_blinked(tmp_path, monkeypatch):
    root = tmp_path / "tree"
    (root / "hi8_a").mkdir(parents=True)
    (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"dvd": "a.mpg"}))
    dv = tmp_path / "hi8_a.dv"
    dv.write_bytes(b"a capture")
    (root / "hi8_a" / "events.json").write_text(json.dumps({"input": str(dv)}))
    row = lambda t, rows: {"tape": "hi8_a", "action": "repair", "dv_time": t, "type": "line", "rows": rows,
                           "field": "even", "frames": "1", "dv_frame": str(round(int(t[3:5]) * 60 * 29.97))}
    rows = [row("00:01:00.000", "100-101"), row("00:02:00.000", "0-1"), row("00:03:00.000", "200-201")]
    decided = {REV.item_key(rows[0]): REV.Decision(("repair",), ""), REV.item_key(rows[1]): REV.Decision(("recapture",), ""),
               REV.item_key(rows[2]): REV.Decision(("recapture", "repair"), "")}
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    monkeypatch.setattr(REV, "plan_decisions", lambda path: decided)
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(survey_to_blink=lambda root: {}, repairs_to_blink=lambda root: 1, misaligned_to_blink=lambda root: 0,
                                                                    saves_waiting=lambda root: 0))
    text = " ".join(" ".join(REV.next_steps(str(root))).split())
    assert "Look at the 2 repair preview(s) beside the damaged frames (0 looked at so far)" in text
    assert f"preview_repairs.py build --findings {root} --dir {tmp_path / 'repair_previews'}" in text
    assert "Blink the 1 decided finding(s) to be spliced or recaptured" in text
    assert text.index("preview_repairs.py serve") < text.index("--repairs --walk")
    (tmp_path / "repair_previews").mkdir()

    def previews(fill="even 100-101"):
        """The previews drawn from the capture as it is now; a verdict on rows[0] given on `fill`."""
        capture = REV.capture_digest(str(dv))
        (tmp_path / "repair_previews" / "items.json").write_text(json.dumps(
            [{"key": REV.item_key(r), "tape": "hi8_a", "capture": capture, "fill_id": f"even {r['rows']} {capture}"}
             for r in (rows[0], rows[2])]))
        (tmp_path / "repair_previews" / "reviews.tsv").write_text(
            f"key\ttape\tverdict\tnote\treviewed_at\tfill\n{REV.item_key(rows[0])}\thi8_a\tfield\t\tx\t{fill} {capture}\n")
    previews(fill="even 96-105")
    text = " ".join(" ".join(REV.next_steps(str(root))).split())
    assert "(0 looked at so far)" in text                     # a verdict on another fill is not this one's
    previews()
    text = " ".join(" ".join(REV.next_steps(str(root))).split())
    assert "Look at the 2 repair preview(s) beside the damaged frames (1 looked at so far)" in text

    def left_out():
        (tmp_path / "repair_previews" / REV.PREVIEWS_LEFT_OUT).write_text(
            "key\ttape\ttime\tframe\tframes\tdv\tdv_id\twhy\n" + "\t".join(
                [REV.item_key(rows[2]), "hi8_a", "00:03:00.000", rows[2]["dv_frame"], "1", str(dv),
                 REV.capture_identity(str(dv)), "frames could not be read"]) + "\n")
    left_out()
    assert "repair preview(s)" not in " ".join(REV.next_steps(str(root)))
    os.utime(dv, (1, 1))                                     # the capture replaced: neither record holds
    assert "(0 looked at so far)" in " ".join(" ".join(REV.next_steps(str(root))).split())
    previews()                                               # drawn again, and looked at again
    left_out()
    assert "repair preview(s)" not in " ".join(REV.next_steps(str(root)))
    (root / "hi8_a" / "events.json").write_text(json.dumps({"input": str(tmp_path / "other.dv")}))
    assert "(0 looked at so far)" in " ".join(" ".join(REV.next_steps(str(root))).split())   # another capture
    (root / "hi8_a" / "events.json").write_text(json.dumps({"input": str(dv)}))
    # A finding of two frames, an item each: looked at once both are.
    capture = REV.capture_digest(str(dv))
    (tmp_path / "repair_previews" / "items.json").write_text(json.dumps(
        [{"key": f"{REV.item_key(rows[0])} f{n}", "finding": REV.item_key(rows[0]), "tape": "hi8_a", "capture": capture,
          "fill_id": "even 100-101"} for n in (1, 2)]))
    reviews = lambda *n: (tmp_path / "repair_previews" / "reviews.tsv").write_text(
        "key\ttape\tverdict\tnote\treviewed_at\tfill\n" + "".join(
            f"{REV.item_key(rows[0])} f{k}\thi8_a\tfield\t\tx\teven 100-101\n" for k in n))
    reviews(1)
    assert REV.item_key(rows[0]) not in REV.previews_looked_at(str(root))
    reviews(1, 2)
    assert REV.previews_looked_at(str(root)) == {REV.item_key(rows[0])}
    rows[2]["dv_frame"] = str(int(rows[2]["dv_frame"]) + 1)  # the finding now on another frame
    assert "(1 looked at so far)" in " ".join(" ".join(REV.next_steps(str(root))).split())


def test_a_changed_alignment_is_checked_and_copied_before_nothing_waits(tmp_path, monkeypatch):
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [])
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [("pair", "w.json", "a.json")])
    stub = SimpleNamespace(survey_to_blink=lambda root: {}, changes_to_blink=lambda root: 2, saves_waiting=lambda root: 0,
                           repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0)
    monkeypatch.setitem(sys.modules, "blink_align", stub)
    text = "\n".join(REV.next_steps(str(tmp_path)))
    assert "Blink the 2 place(s) where the corrected alignment differs most" in text and "--changes --walk" in text
    assert text.index("--changes --walk") < text.index("--copy-alignments") and "Nothing waits" not in text
    assert "Blinks: still to make, in step 1 below." in text and "2. Last, once step 1 is done: copy" in text
    stub.repairs_to_blink = lambda root: 3
    text = "\n".join(REV.next_steps(str(tmp_path)))
    assert "Blinks: still to make, in steps 1 and 2 below." in text and "Last, once steps 1 and 2 are done" in text
    stub.changes_to_blink = stub.repairs_to_blink = lambda root: 0   # every blink made: only the copy is left
    text = "\n".join(REV.next_steps(str(tmp_path)))
    assert "--changes" not in text and "--copy-alignments" in text and "read-write first" in text
    flat = " ".join(text.split())
    assert "Blinks: none to make." in flat and "made and installed." in flat
    assert flat.index("Blinks: none") < flat.index("Next, in order") < flat.index("1. Copy the corrected alignments")
    stub.saves_waiting = lambda root: 2                         # blinked, not yet installed
    flat = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "Blinks: none to make." in flat and "step 1 installs the saves still waiting" in flat
    assert "1. Install the 2 blink save(s)" in flat and "2. Copy the corrected alignments" in flat


def test_changes_to_blink_counts_what_changes_would_blink(tmp_path, monkeypatch, capsys):
    root, working, _ = blink_pair(tmp_path)
    pairs = pairs_of(root)
    monkeypatch.setattr(BLK, "changed_pairs", lambda root, **k: pairs)
    count = BLK.changes_to_blink(str(root))
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--changes", "--list"])
    assert BLK.main() == 0
    listed = sum(1 for line in capsys.readouterr().out.splitlines() if line.lstrip()[:2].rstrip(".").isdigit())
    assert count == listed >= 1


def test_the_changes_count_and_the_command_see_the_same_waiting_download(tmp_path, monkeypatch, capsys):
    # A Save Offset download waiting in the browser's folder covers its
    # moment for --changes; the summary's count must see it too.
    root, working, _ = blink_pair(tmp_path)
    pairs = pairs_of(root)
    monkeypatch.setattr(BLK, "changed_pairs", lambda root, **k: pairs)
    downloads = tmp_path / "Downloads"
    downloads.mkdir()

    def command_says():
        monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--changes", "--list",
                                          "--downloads", str(downloads)])
        assert BLK.main() == 0
        return capsys.readouterr().out
    plan = BLK.changes_plan(pairs, 3, 1.0, 60)
    assert len(plan) == 1 and BLK.changes_to_blink(str(root), downloads=str(downloads)) == 1
    assert "Nothing left to blink" not in command_says()
    region = plan[0][2]
    blinks = root / "blinks" / "s"
    (blinks / "capture_01").mkdir(parents=True)
    (blinks / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pairs[0], 1, region, "capture_01", ""))
    blink_download(root, downloads / "alignment.json", round(region.left_secs, 3), round(region.new_offset, 6))
    assert BLK.changes_to_blink(str(root), downloads=str(downloads)) == 0
    assert "Nothing left to blink" in command_says()


def test_a_changed_region_beside_a_located_jump_is_already_measured(tmp_path, monkeypatch, capsys):
    # The working alignment differs most from the archive's right beside a
    # jump the blinks located; a blink reading 2 s away, no step between,
    # measured that moment, so --changes and its count leave it out.
    root, working, _ = blink_pair(tmp_path)
    pairs = pairs_of(root)
    fresh = BLK.changed_pairs
    monkeypatch.setattr(BLK, "changed_pairs", lambda root, **k: pairs)
    (region,) = [e[2] for e in BLK.changes_plan(pairs, 3, 1.0, 60)]
    assert BLK.changes_to_blink(str(root), downloads=str(tmp_path / "none")) == 1
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": region.dv_secs + 2.0 + 1.2, "offset": 1.2,
                                   "saved_by": "blink_compare.sh, beside", "reviewed_at": "2026-09-28T10:00:00Z"})
    model["offset_points"].sort(key=lambda p: p["secs"])
    working.write_text(json.dumps(model))
    pairs[:] = fresh(str(root), standard=lambda path: (NTSC, 2000.0))
    assert BLK.changes_to_blink(str(root), downloads=str(tmp_path / "none")) == 0
    monkeypatch.setattr(sys, "argv", ["blink_align.py", "--root", str(root), "--changes", "--list",
                                      "--downloads", str(tmp_path / "none")])
    assert BLK.main() == 0
    assert "Nothing left to blink" in capsys.readouterr().out


def test_every_pair_with_a_working_alignment_finds_its_archive(tmp_path):
    # A build records the file it judged against as "alignment" -- the
    # working one -- and the archive as "archive_alignment"; a pair with no
    # proposal folder is found through the latter.
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    (root / REV.ALIGNMENT_DIR / "pair.review" / "manifest.json").unlink()
    (root / "capture").mkdir()
    (root / "capture" / "verdicts.json").write_text(json.dumps({"alignment": str(working),
                                                                "archive_alignment": str(archive)}))
    assert REV.archive_alignment_for(str(root), str(working)) == str(archive)
    assert [c[0] for c in REV.accepted_alignment_changes(str(root))] == ["pair"]


# The sizes a working alignment records are part of what --copy-alignments copies: a
# player uses the archive's copy only at the sizes its files have now.
def test_new_file_sizes_are_a_change_to_copy_to_the_archive(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    model = json.loads(working.read_text())
    model["offset_points"] = json.loads(archive.read_text())["offset_points"]      # the archive's points only
    working.write_text(json.dumps(model))
    assert REV.accepted_alignment_changes(str(root)) == []
    working.write_text(json.dumps({**model, "left_file_size": 310, "right_file_size": 1200}))
    assert [c[0] for c in REV.accepted_alignment_changes(str(root))] == ["pair"]
    archive.write_text(json.dumps({**json.loads(archive.read_text()), "left_file_size": 310,
                                   "right_file_size": 1200}))
    assert REV.accepted_alignment_changes(str(root)) == []


# --copy-alignments puts each corrected working alignment beside its DVD, the
# copy the players and chapter seeding start from. It checks every pair
# before writing, copies nothing when any is not ready, asks first, and keeps
# the old copy as a backup.
def answer(monkeypatch, text):
    import io
    monkeypatch.setattr(sys, "stdin", io.StringIO(text))


def test_copy_alignments_replaces_the_copy_beside_the_dvd_and_keeps_a_backup(tmp_path, monkeypatch, capsys):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    before = archive.read_bytes()
    answer(monkeypatch, "maybe\ny\n")                       # anything but y or n asks again
    assert REV.copy_alignments(str(root), assume_yes=False) == 0
    out = capsys.readouterr().out
    assert "2 -> 3 point(s): 1 added, 0 replaced by a blink" in out and "Answer y or n." in out
    assert archive.read_bytes() == working.read_bytes()
    (backup,) = (tmp_path / "pair.annotations").glob("alignment.json.bak-*")
    assert backup.read_bytes() == before
    assert REV.accepted_alignment_changes(str(root)) == []             # the plan's step is done
    assert REV.copy_alignments(str(root), assume_yes=False) == 0
    assert "Nothing to copy" in capsys.readouterr().out


@pytest.mark.parametrize("reply", ["n\n", ""])                    # a no, or input closed before an answer
def test_copy_alignments_writes_nothing_without_a_yes(tmp_path, monkeypatch, capsys, reply):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    before = archive.read_bytes()
    answer(monkeypatch, reply)
    assert REV.copy_alignments(str(root), assume_yes=False) == 0
    assert "Nothing copied." in capsys.readouterr().out
    assert archive.read_bytes() == before
    assert list((tmp_path / "pair.annotations").glob("*.bak-*")) == []


def test_copy_alignments_refuses_a_point_no_blink_passed(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    before = archive.read_bytes()
    model = json.loads(working.read_text())
    model["offset_points"].append({"secs": 500.0, "offset": 1.4, "saved_by": "a proposal"})
    working.write_text(json.dumps(model))
    assert REV.copy_alignments(str(root), assume_yes=True) == 1
    err = capsys.readouterr().err
    assert "Nothing copied" in err and "1 point(s)" in err and "--points --walk" in err
    assert archive.read_bytes() == before


# A point in the copy beside the DVD that the working alignment lacks is lost
# by copying, unless a blink replaced it (the pair's declined record): then
# the copy changed after the tree took it, and nothing is written.
def test_copy_alignments_refuses_to_lose_a_point_only_the_archive_holds(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"
    extra = {"secs": 700.0, "offset": 1.1}
    data = json.loads(archive.read_text())
    data["offset_points"].append(extra)
    archive.write_text(json.dumps(data))
    before = archive.read_bytes()
    assert REV.copy_alignments(str(root), assume_yes=True) == 1
    assert "copying would lose them" in capsys.readouterr().err
    assert archive.read_bytes() == before
    (root / "alignment" / "pair.declined.json").write_text(json.dumps({"points": [{"point": extra}]}))
    assert REV.copy_alignments(str(root), assume_yes=True) == 0
    assert "1 replaced by a blink" in capsys.readouterr().out
    assert archive.read_bytes() == working.read_bytes()


def test_copy_alignments_copies_nothing_that_changed_while_asked(tmp_path, monkeypatch, capsys):
    root, working, _ = blink_pair(tmp_path)
    archive = tmp_path / "pair.annotations" / "alignment.json"

    def edited_meanwhile(question):
        archive.write_text(archive.read_text() + " ")
        return True
    monkeypatch.setattr(REV, "ask_yes_no", edited_meanwhile)
    assert REV.copy_alignments(str(root), assume_yes=False) == 1
    assert "changed while the question was open" in capsys.readouterr().err
    assert list((tmp_path / "pair.annotations").glob("*.bak-*")) == []


@pytest.mark.skipif(hasattr(os, "geteuid") and os.geteuid() == 0, reason="root writes into a read-only folder")
def test_copy_alignments_says_how_to_write_a_read_only_folder(tmp_path, capsys):
    root, working, _ = blink_pair(tmp_path)
    folder = tmp_path / "pair.annotations"
    before = (folder / "alignment.json").read_bytes()
    folder.chmod(0o555)
    try:
        assert REV.copy_alignments(str(root), assume_yes=True) == 1
    finally:
        folder.chmod(0o755)
    err = capsys.readouterr().err
    assert "remount it read-write" in err and "0 of 1 copied before this one" in err
    assert (folder / "alignment.json").read_bytes() == before


def test_a_backup_never_replaces_an_earlier_one(tmp_path):
    target = tmp_path / "alignment.json"
    target.write_text("{}")
    (tmp_path / "alignment.json.bak-20261125-100000").write_text("earlier")
    assert REV._backup_name(str(target), "20261125-100000") == f"{target}.bak-20261125-100000-2"


def test_a_survey_blink_within_half_a_survey_interval_answers_a_changed_region(tmp_path, monkeypatch):
    root, working, _ = blink_pair(tmp_path)
    pairs = pairs_of(root)
    fresh = BLK.changed_pairs
    monkeypatch.setattr(BLK, "changed_pairs", lambda root, **k: pairs)
    (region,) = [e[2] for e in BLK.changes_plan(pairs, 3, 1.0, 60)]
    none = str(tmp_path / "none")

    def with_reading(dv):
        model = json.loads(working.read_text())
        model["offset_points"] = [p for p in model["offset_points"] if "survey" not in str(p.get("saved_by"))]
        model["offset_points"].append({"secs": dv + 1.1, "offset": 1.1, "saved_by": "blink_compare.sh, survey",
                                       "reviewed_at": "2026-09-28T10:00:00Z"})
        model["offset_points"].sort(key=lambda p: p["secs"])
        working.write_text(json.dumps(model))
        pairs[:] = fresh(str(root), standard=lambda path: (NTSC, 2000.0))
        return BLK.changes_to_blink(str(root), downloads=none)
    assert BLK.CHANGE_REACH == REV.SURVEY_MINUTES * 30.0
    assert with_reading(region.dv_secs + BLK.CHANGE_REACH - 10.0) == 0
    assert with_reading(region.dv_secs + BLK.CHANGE_REACH + 60.0) == 1


def test_a_waiting_download_is_installed_before_the_archive_copy(tmp_path, monkeypatch):
    # A Save Offset download from this tree's blinks changes the working
    # alignment when installed: the summary says so before --copy-alignments.
    root, working, _ = blink_pair(tmp_path)
    downloads = tmp_path / "Downloads"
    downloads.mkdir()
    (root / "blinks" / "s" / "capture_01").mkdir(parents=True)
    pairs = pairs_of(root)
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs)
    assert BLK.saves_waiting(str(root), str(downloads)) == 0
    blink_download(root, downloads / "alignment.json", 401.1, 1.1333)
    assert BLK.saves_waiting(str(root), str(downloads)) == 1
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [])
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [("pair", str(working), "a.json")])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(
        survey_to_blink=lambda root: {},
        saves_waiting=lambda root: BLK.saves_waiting(root, str(downloads)), changes_to_blink=lambda root: 0,
        repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0))
    text = "\n".join(REV.next_steps(str(root)))
    assert "Install the 1 blink save(s) waiting in a walk's folder or the download folder" in text
    assert text.index("--install") < text.index("--copy-alignments")


def test_a_blank_blink_measures_nothing_beside_it(tmp_path, monkeypatch):
    # A blink that found no picture covers its own moment, not the 5 minutes
    # a reading of the offset answers.
    root, working, _ = blink_pair(tmp_path)
    pairs = pairs_of(root)
    monkeypatch.setattr(BLK, "changed_pairs", lambda root, **k: pairs)
    (region,) = [e[2] for e in BLK.changes_plan(pairs, 3, 1.0, 60)]
    none = str(tmp_path / "none")
    assert BLK.changes_to_blink(str(root), downloads=none) == 1
    blank = BLK.spot(pairs[0], region.dv_secs + 250.0, 60)
    folder = root / "blinks" / "w" / "blank_01"
    folder.mkdir(parents=True)
    (folder / "blank.json").write_text(json.dumps({"dv_secs": blank.dv_secs, "reason": "no picture"}))
    (root / "blinks" / "w" / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pairs[0], 1, blank, "blank_01", ""))
    assert blank.dv_secs in BLK.covered_moments(str(root), pairs, none)["capture"]
    assert blank.dv_secs not in BLK.measured_moments(str(root), pairs, none)["capture"]
    assert BLK.changes_to_blink(str(root), downloads=none) == 1


def test_every_step_of_the_summary_gives_a_whole_command(tmp_path, monkeypatch):
    # Printed commands run as they stand, from anywhere: the script by its
    # full path, never a path relative to the repository.
    (tmp_path / "hi8_a").mkdir()
    (tmp_path / "hi8_a" / "verdicts.json").write_text(json.dumps({"dvd": "a.mpg"}))
    rows = [{"tape": "hi8_a", "action": a, "dv_time": f"00:0{n}:00.000", "type": "line", "rows": "1-2",
             "frames": "1"} for n, a in enumerate(("recapture", "repair", "inspect"), 1)]
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: rows)
    monkeypatch.setattr(REV, "plan_decisions", lambda path: {})
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(1, 1, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [("hi8_a", 1)])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [("pair", "w.json", "a.json")])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(survey_to_blink=lambda root: {}, repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 0, saves_waiting=lambda root: 1,
                                                                     changes_to_blink=lambda root: 1))
    lines = REV.next_steps(str(tmp_path))
    commands = [l.strip() for l in lines if l.startswith("       ") and not l.startswith("        ")]
    assert len(commands) == 8                     # install, proposals, points, changes, rebuild, 2 GUI, copy
    assert all(c.startswith("/") and not c.startswith("$") for c in commands)
    text = " ".join(" ".join(lines).split())                  # the explanations are wrapped
    assert "1 proposing recapture, 1 proposing repair, 1 proposing inspect" in text
    assert f"decide_dropouts_gui.py --root {tmp_path} --tape hi8_a" in text
    assert "Click the box for what the moment needs" in text and "blink this moment" in text
    assert "REVIEW_PLAN.md" in text and "keyboard shortcuts, for speed" in text


def fake_blink(pair, region, out_dir, frames, delay=0.0):
    """blink_align.blink without the extraction: a page in a new folder,
    refusing one that exists as blink_compare.sh does."""
    import time
    time.sleep(delay)
    os.makedirs(out_dir)
    open(os.path.join(out_dir, "index.html"), "w").write("<html><body><p>blink</p></body></html>")
    return SimpleNamespace(returncode=0, stdout="", stderr="")


def gui_blink_tree(tmp_path):
    """A findings tree with one recapture finding on a tape that has a DVD
    pair, as the GUI's blink sees it: (root, working, key, pairs)."""
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    row = plan_row("capture", "00:06:40.000", 11988, "recapture", verdict="DV only")
    (root / "capture" / row["stills"]).write_bytes(b"\x89PNG fake")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    REV.write_plan(str(root))
    return root, working, REV.item_key(row), {p.tape: p for p in pairs_of(root)}


def test_a_blink_save_that_does_not_install_is_reported_and_set_aside(tmp_path, monkeypatch):
    root, working, key, pairs = gui_blink_tree(tmp_path)
    monkeypatch.setattr(GUI.blk, "blink", fake_blink)
    monkeypatch.setattr(GUI.blk, "every_pair", lambda root: pairs_of(root))
    name = GUI.make_blink(str(root), key, pairs)
    folder = root / "blinks" / "gui" / name
    before = working.read_text()
    with pytest.raises(ValueError, match="not installed"):
        GUI.install_blink(str(root), name, {
            "aligned_by": "blink_compare.sh", "aligned_at": "2026-09-28T12:00:00Z", "aligned_at_secs": 401.0,
            "offset": 1.1, "left_file": "dvd.mpg", "right_file": "another.dv", "survey_dir": str(folder)})
    assert not list(folder.glob("pending_offset_*")) and list(folder.glob("rejected_offset_*"))
    assert working.read_text() == before
    assert REV.pending_readings(str(root), "dvd.mpg", "capture.dv") == []


# With the DV shown beside its donor capture, the blink is against the donor:
# at the moment the build placed there, apart from the DVD's blinks, and its
# save says on the finding whether the donor frame is right -- the DVD
# alignment untouched.
def test_a_blink_against_the_donor_checks_the_donor_frame_and_not_the_alignment(tmp_path, monkeypatch):
    root, working, key, pairs = gui_blink_tree(tmp_path)
    (root / "capture" / "verdicts.json").write_text(json.dumps({"dv": str(tmp_path / "capture.dv")}))
    row = dict(GUI.find_row(str(root), key), donor_file=str(tmp_path / "donor.dv"), donor_time="00:06:50.844")
    monkeypatch.setattr(GUI, "find_row", lambda root, k: row)
    monkeypatch.setattr(GUI.blk, "dv_standard", lambda path: (NTSC, 5000.0))
    made = []
    monkeypatch.setattr(GUI.blk, "blink", lambda pair, region, out_dir, frames: (made.append((pair, region)),
                                                                                 fake_blink(pair, region, out_dir, frames))[1])
    before = working.read_text()
    name = GUI.make_blink(str(root), key, pairs, donor=True)
    pair, region = made[0]
    assert pair.new["right_file"].endswith("donor.dv") and pair.new["left_file"].endswith("capture.dv")
    assert region.left_secs == 400.0 and region.new_offset == pytest.approx(400.0 - 410.844)
    assert (root / "donor_blinks" / name / "donor.json").exists()
    assert not (root / "blinks" / "gui" / "regions.tsv").exists()          # nothing for an install to find
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "2026-09-30T10:00:00Z", "aligned_at_secs": 400.0,
            "offset": 400.0 - 410.844}
    assert GUI.install_donor_blink(str(root), name, save) == "donor blink 2026-09-30: the donor frame is the right one."
    said = GUI.install_donor_blink(str(root), name, dict(save, aligned_at="2026-09-30T10:05:00Z",
                                                         offset=400.0 - 410.844 + 2 / NTSC))
    assert "+2 frame(s) off" in said and "00:06:50.777" in said
    note = REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key].note
    assert "the donor frame is the right one." in note and "+2 frame(s) off" in note
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert e["note"] == note                                              # kept in the ledger at once
    assert working.read_text() == before                                  # the DVD alignment untouched
    assert list((root / "donor_blinks" / name).glob("donor_offset_*")) and \
        not list((root / "donor_blinks" / name).glob("pending_offset_*"))


# The page remembers where you were in the browser, per address: the GUI
# serves on the same port every time, and says so when it cannot.
def test_the_page_is_served_on_the_same_port_every_time(tmp_path, monkeypatch, capsys):
    import socket, sys
    root = gui_tree(tmp_path)
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        free = probe.getsockname()[1]
    monkeypatch.setattr(GUI, "DEFAULT_PORT", free)
    monkeypatch.setattr(GUI.ThreadingHTTPServer, "serve_forever", lambda self: (_ for _ in ()).throw(KeyboardInterrupt))
    monkeypatch.setattr(sys, "argv", ["decide_dropouts_gui.py", "--root", str(root), "--no-open", "--no-plan"])
    assert GUI.main() == 0
    assert f"Review: http://127.0.0.1:{free}/" in capsys.readouterr().out
    # Taken (the page still running elsewhere): another port, and a warning.
    busy = GUI.serve(str(root), free)
    try:
        assert GUI.main() == 0
        out = capsys.readouterr()
        assert f":{free}/" not in out.out and "already running" in out.err
    finally:
        busy.server_close()


def test_two_blink_requests_at_once_get_their_own_folders(tmp_path, monkeypatch):
    import threading
    root, working, key, pairs = gui_blink_tree(tmp_path)
    monkeypatch.setattr(GUI.blk, "blink", lambda *a: fake_blink(*a, delay=0.3))
    names = []
    threads = [threading.Thread(target=lambda: names.append(GUI.make_blink(str(root), key, pairs))) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert len(set(names)) == 2
    rows = (root / "blinks" / "gui" / "regions.tsv").read_text().splitlines()
    assert rows[0].startswith("tape\t") and sorted(r.split("\t")[10] for r in rows[1:]) == sorted(names)


def test_a_finding_is_blinked_from_the_decisions_page(tmp_path, monkeypatch):
    # "blink this moment": a blink at the finding's moment opens in the same
    # tab, its Save Offset installs the reading at once and writes what it
    # showed onto the finding, and the page goes back to the finding.
    import threading, urllib.request, urllib.parse
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    row = plan_row("capture", "00:06:40.000", 11988, "recapture", verdict="DV only")
    (root / "capture" / row["stills"]).write_bytes(b"\x89PNG fake")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    REV.write_plan(str(root))
    key = REV.item_key(row)
    pairs = {p.tape: p for p in pairs_of(root)}

    monkeypatch.setattr(GUI.blk, "blink", fake_blink)
    monkeypatch.setattr(GUI.blk, "every_pair", lambda root: pairs_of(root))
    assert [i["blinkable"] for i in GUI.items(str(root), blinkable=set(pairs))] == [True]
    server = GUI.serve(str(root), 0, pairs=pairs)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def post(path, data):
        req = urllib.request.Request(base + path, json.dumps(data).encode(), {"Content-Type": "application/json"})
        return json.loads(urllib.request.urlopen(req).read())
    try:
        url = post("/api/blink", {"key": key})["url"]
        page = urllib.request.urlopen(base + url).read().decode()
        assert 'window.BLINK_POST = "/blink/' in page and "back without saving" in page
        name = url.split("/")[2]
        assert key in (root / "blinks" / "gui" / "regions.tsv").read_text()        # the finding it is for
        region = pairs["capture"].new
        offset = CLS.offset_for_dv(region, 1, 400.0) + 2 / NTSC                   # two frames off: nudged
        reply = post(f"/blink/{name}/save", {
            "aligned_by": "blink_compare.sh", "aligned_at": "2026-09-28T12:00:00Z",
            "aligned_at_secs": round(400.0 + CLS.offset_for_dv(region, 1, 400.0), 6), "offset": round(offset, 6),
            "left_file": "dvd.mpg", "right_file": "capture.dv",
            "survey_dir": str(root / "blinks" / "gui" / name)})
        back = json.loads(urllib.parse.unquote(reply["next"].split("#", 1)[1]))
        assert back["key"] == key and "Installed" in back["said"]
        dec = REV.plan_decisions(str(root / "REVIEW_PLAN.md"))[key]
        assert "misaligned" in dec.marks and "frame(s) off; the alignment is corrected" in dec.note
        assert any(p["offset"] == round(offset, 6) for p in json.loads(working.read_text())["offset_points"])
    finally:
        server.shutdown()
        server.server_close()


def test_a_cluster_is_shown_by_its_strongest_event_in_the_visible_picture():
    # The top line measures strongest (nothing above it to fill from) but is
    # in the overscan: it must not stand for damage further down.
    top = {"type": "line", "start_secs": 10.0, "rows": [0, 1], "peak_value": 100.0, "cluster": 0}
    low = {"type": "line", "start_secs": 12.0, "rows": [470, 471], "peak_value": 54.0, "cluster": 0}
    lower = {"type": "line", "start_secs": 14.0, "rows": [200, 203], "peak_value": 30.0, "cluster": 0}
    only_top = {"type": "line", "start_secs": 90.0, "rows": [0, 3], "peak_value": 40.0, "cluster": 1}
    record = {"events": [top, low, lower, only_top],
              "clusters": [{"count": 3, "start_secs": 10.0, "end_secs": 14.0},
                           {"count": 1, "start_secs": 90.0, "end_secs": 90.0}]}
    reps = CLS.representatives(record, all_events=False)
    assert [(e["rows"], e["cluster_count"]) for e in reps] == [([470, 471], 3), ([0, 3], 1)]
    assert CLS.in_overscan(top) and CLS.in_overscan(only_top) and not CLS.in_overscan(low)
    assert len(CLS.representatives(record, all_events=True)) == 4


# A moment marked by hand is judged as a finding of its own even inside a
# cluster: as one of the cluster it would not be shown, and the mark says
# that moment matters. The cluster is still represented by its strongest
# event, and the scene's test still applies to the marked one.
def test_a_marked_event_in_a_cluster_is_judged_on_its_own():
    strong = {"type": "line", "start_secs": 10.0, "start_frame": 300, "rows": [100, 101], "peak_value": 80.0, "cluster": 0}
    marked = {"type": "line", "start_secs": 11.0, "start_frame": 330, "rows": [238, 239], "peak_value": 20.0, "cluster": 0,
              "source": "full scan; glitches.tsv 00:00:11.000: line across center of screen"}
    weak = {"type": "line", "start_secs": 12.0, "start_frame": 360, "rows": [50, 51], "peak_value": 10.0, "cluster": 0}
    record = {"events": [strong, marked, weak], "clusters": [{"count": 3, "start_secs": 10.0, "end_secs": 12.0}]}
    reps = CLS.representatives(record, all_events=False)
    assert [(e["start_frame"], e.get("cluster_count")) for e in reps] == [(300, 3), (330, None)]
    # Marked and strongest: it represents the cluster, once.
    lead = dict(marked, peak_value=99.0)
    reps = CLS.representatives({"events": [strong, lead, weak], "clusters": record["clusters"]}, all_events=False)
    assert [(e["start_frame"], e.get("cluster_count")) for e in reps] == [(330, 3)]
    # The scene's own detail is set aside, marked or not.
    reps = CLS.representatives(record, all_events=False, scene=lambda ev: (ev["start_frame"] == 330, ""))
    assert [e["start_frame"] for e in reps] == [300]
    assert CLS.is_marked(marked) and not CLS.is_marked(strong)
    assert not CLS.is_marked({"source": "scan near the mark at 00:00:11.000"})


# The review decided a cluster's strongest event and acted on it: every event
# of that cluster is judged on its own -- the others were never shown, and
# where one is a dropout so, as often as not, are they. A decided event inside
# a cluster whose decision did not act is judged on its own too, the cluster
# still represented by its strongest; the kind must agree, and the scene's
# test still applies.
def test_a_decided_cluster_is_judged_whole_and_a_decided_event_on_its_own():
    def ev(frame, peak, cluster):
        return {"type": "line", "start_frame": frame, "frame_count": 1, "start_secs": frame / 30, "rows": [100, 101],
                "peak_value": peak, "cluster": cluster}
    record = {"events": [ev(300, 80, 0), ev(330, 20, 0), ev(360, 10, 0), ev(900, 80, 1), ev(930, 20, 1), ev(960, 10, 1)],
              "clusters": [{"count": 3, "start_secs": 10.0, "end_secs": 12.0}, {"count": 3, "start_secs": 30.0, "end_secs": 32.0}]}
    frames = lambda reps: [(e["start_frame"], e.get("cluster_count")) for e in reps]
    assert frames(CLS.representatives(record, all_events=False)) == [(300, 3), (900, 3)]
    acted = [{"frame": 300, "frames": 1, "type": "line", "marks": "splice,repair"}]
    assert frames(CLS.representatives(record, all_events=False, decided=acted)) == \
        [(300, None), (330, None), (360, None), (900, 3)]
    ignored = [{"frame": 900, "frames": 1, "type": "line", "marks": "ignore"},
               {"frame": 932, "frames": 1, "type": "line", "marks": "ignore"},       # within two frames of 930
               {"frame": 960, "frames": 1, "type": "band", "marks": "ignore"}]       # another kind
    assert frames(CLS.representatives(record, all_events=False, decided=ignored)) == [(300, 3), (900, 3), (930, None)]
    # A decided event acted on, not the strongest: its cluster is shown whole.
    assert frames(CLS.representatives(record, all_events=False, decided=[dict(acted[0], frame=961)])) == \
        [(300, 3), (900, None), (930, None), (960, None)]
    reps = CLS.representatives(record, all_events=False, scene=lambda e: (e["start_frame"] == 330, ""), decided=acted)
    assert frames(reps) == [(300, None), (360, None), (900, 3)]


# The build gives the judge the ledger's decisions on the tape it judges.
def test_the_judge_is_given_the_tapes_decisions(tmp_path):
    entry = lambda tape, frame, kind, marks: {"key": f"{tape} {frame}", "tape": tape, "dv_frame": frame,
                                              "dv_time": "", "type": kind, "rows": "1-2", "frames": "2",
                                              "marks": marks, "note": ""}
    REV.write_review_ledger(str(tmp_path), [entry("t1", "300", "line", "splice"), entry("t2", "40", "band", "ignore"),
                                           entry("t1", "", "mark", "recapture"), entry("t1", "9", "band", "")])
    assert REV.decided_events(str(tmp_path), "t1") == [
        {"frame": 9, "frames": 2, "type": "band", "marks": ""}, {"frame": 300, "frames": 2, "type": "line", "marks": "splice"}]
    assert "decided" in CLS.NOT_JUDGING


# The picture's own horizontal detail -- a grille, a fence rail -- makes the
# field disparity a dropout makes when it moves between the two fields. It
# is there in the frames either side too; a dropout is not.
def scene_frames(seed=1):
    import numpy as np
    rng = np.random.default_rng(seed)
    return lambda: np.clip(100 + rng.normal(0, 2, (480, 720)), 0, 255).astype(np.uint8)


def test_a_moving_edge_is_the_scene_and_a_dropout_is_not():
    base = scene_frames()
    before = base()
    before[200:204, 100:600] = 220                            # a bright rail
    after = before.copy()
    moved = base()                                            # its two fields a line apart
    for y in range(196, 210):
        if (y % 2 and 200 <= y < 204) or (not y % 2 and 201 <= y < 205):
            moved[y, 100:600] = 220
    is_scene, detail, _ = CLS.scene_detail({-1: before, 0: moved, 1: after}, (200, 205))
    assert is_scene and "edge" in detail
    # A dropout: one line of one field, on flat picture, in this frame only.
    hit = base()
    hit[251, 100:400] = 235
    assert not CLS.scene_detail({-1: base(), 0: hit, 1: base()}, (250, 251))[0]
    # The same streak left in the frames either side is not a dropout either.
    assert CLS.scene_detail({-1: hit.copy(), 0: hit, 1: hit.copy()}, (250, 251))[0]

    # A dropout beside an edge that stays: the rail is in the frames either
    # side, the dropout's streak is not, so the rail cannot stand for it.
    rail = base()
    rail[203:206, 100:600] = 220
    struck = rail.copy()
    struck[200, 100:600] = 40
    assert not CLS.scene_detail({-1: rail.copy(), 0: struck, 1: rail.copy()}, (200, 201))[0]
    # The detector can join the two into one span: the rail's rows must not
    # speak for the dropout's, which keeps the event and is the one named.
    for span in ((200, 203), (198, 207)):
        is_scene, detail, against = CLS.scene_detail({-1: rail.copy(), 0: struck, 1: rail.copy()}, span)
        assert not is_scene and detail.startswith("row 200:") and against      # kept against the rail's row


# The detector merges consecutive flagged frames into one event: a moving
# rail in its first frame must not speak for a dropout in its second.
def test_every_frame_of_a_merged_event_is_tested(monkeypatch):
    base = scene_frames(2)
    rail = base()
    rail[200:204, 100:600] = 220
    moved = base()                                            # the rail's two fields a line apart
    for y in range(196, 210):
        if (y % 2 and 200 <= y < 204) or (not y % 2 and 201 <= y < 205):
            moved[y, 100:600] = 220
    struck = rail.copy()
    struck[208, 100:600] = 40                                 # a dropout in the second frame only
    frames = {99: rail, 100: moved, 101: struck, 102: rail.copy()}
    monkeypatch.setattr(CLS, "gray_frame", lambda path, is_dv, f, *a: frames.get(f))
    test = CLS.dv_scene_test("cap.dv")
    ev = {"type": "line", "start_frame": 100, "rows": [200, 209]}
    assert test(dict(ev, frame_count=1))[0]                   # the rail's frame alone: the scene
    is_scene, detail, frame = test(dict(ev, frame_count=2))
    assert not is_scene and detail.startswith("frame 101, row 208:") and frame == 101
    # A finding kept that way carries the frame to the log and the stills.
    record = {"events": [dict(ev, frame_count=2, start_secs=3.3)], "clusters": []}
    kept = CLS.representatives(record, all_events=False, scene=test)
    assert kept[0]["scene_kept"] == {"frame": 101, "detail": detail}
    assert "frame 101, row 208" in CLS.scene_kept_line(kept[0])[0]
    # An event kept with no scene evidence against it carries nothing.
    plain = {"type": "line", "start_frame": 101, "frame_count": 1, "rows": [207, 209], "start_secs": 3.4}
    assert test(plain) == (False, "", None)


# A long event's still samples five of its frames: the one that kept it from
# the scene filter is always among them.
def test_the_frame_that_kept_an_event_is_in_its_still():
    assert CLS.sample_event_frames(100, 10) == [100, 102, 104, 107, 109]
    assert CLS.sample_event_frames(100, 10, keep=101) == [100, 101, 104, 107, 109]
    assert CLS.sample_event_frames(100, 10, keep=105) == [100, 102, 105, 107, 109]
    assert CLS.sample_event_frames(100, 10, keep=109) == [100, 102, 104, 107, 109]    # the last is always there
    assert CLS.sample_event_frames(100, 3, keep=101) == [100, 101, 102]


def test_a_cluster_is_represented_by_its_strongest_event_that_is_not_the_scene():
    grille = {"type": "line", "start_secs": 10.0, "start_frame": 300, "rows": [262, 263], "peak_value": 90.0, "cluster": 0}
    real = {"type": "line", "start_secs": 12.0, "start_frame": 360, "rows": [100, 101], "peak_value": 50.0, "cluster": 0}
    rail = {"type": "line", "start_secs": 90.0, "start_frame": 2700, "rows": [40, 41], "peak_value": 60.0, "cluster": 1}
    alone = {"type": "line", "start_secs": 95.0, "start_frame": 2850, "rows": [40, 41], "peak_value": 60.0}
    record = {"events": [grille, real, rail, alone],
              "clusters": [{"count": 2, "start_secs": 10.0, "end_secs": 12.0},
                           {"count": 1, "start_secs": 90.0, "end_secs": 90.0}]}
    scene = lambda ev: (ev["start_frame"] in (300, 2700, 2850), "")
    reps = CLS.representatives(record, all_events=False, scene=scene)
    assert [(e["start_frame"], e.get("cluster_count")) for e in reps] == [(360, 2)]   # the rail's cluster and the lone event set aside
    assert [e["start_frame"] for e in CLS.representatives(record, all_events=True, scene=scene)] == [360]
    # However many of a cluster's stronger events are the scene's detail, a
    # dropout among them still represents it.
    fence = [{"type": "line", "start_secs": 10.0 + k, "start_frame": 300 + k, "rows": [262, 263],
              "peak_value": 90.0 - k, "cluster": 0} for k in range(40)]
    dropout = {"type": "line", "start_secs": 60.0, "start_frame": 1800, "rows": [100, 101], "peak_value": 20.0, "cluster": 0}
    record = {"events": fence + [dropout], "clusters": [{"count": 41, "start_secs": 10.0, "end_secs": 60.0}]}
    reps = CLS.representatives(record, all_events=False, scene=lambda ev: (ev["start_frame"] < 1800, ""))
    assert [(e["start_frame"], e["cluster_count"]) for e in reps] == [(1800, 41)]


# Zooming keeps the point looked at at the view's centre, a picture narrower
# than the view included: it is centred by a margin, which is not picture.
ZOOM_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const els = {};
function el(id) {
  if (els[id]) return els[id];
  const e = els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() {}, innerHTML: '', children: []};
  if (id === 'view') {
    Object.assign(e, {clientWidth: 1200, clientHeight: 800, _l: 0, _t: 0});
    const room = (size, client) => Math.max(0, size - client);
    Object.defineProperty(e, 'scrollLeft', {get() { return this._l; },
      set(x) { this._l = Math.min(room(els.img.offsetWidth, this.clientWidth), Math.max(0, x)); }});
    Object.defineProperty(e, 'scrollTop', {get() { return this._t; },
      set(x) { this._t = Math.min(room(els.img.offsetHeight + els.img.offsetTop, this.clientHeight), Math.max(0, x)); }});
  }
  if (id === 'img') {
    Object.assign(e, {naturalWidth: 700, naturalHeight: 800});
    Object.defineProperty(e, 'offsetWidth', {get() { return parseFloat(this.style.width) || 0; }});
    Object.defineProperty(e, 'offsetHeight', {get() { return parseFloat(this.style.height) || 0; }});
    Object.defineProperty(e, 'offsetLeft', {get() { return Math.max(0, (els.view.clientWidth - this.offsetWidth) / 2); }});
    Object.defineProperty(e, 'offsetTop', {get() { return parseFloat(this.style.marginTop) || 0; }});
  }
  return e;
}
global.document = {getElementById: el, addEventListener() {}, querySelectorAll: () => []};
global.window = {addEventListener() {}};
global.localStorage = {getItem: () => null, setItem() {}};
global.location = {hash: ''};
global.history = {replaceState() {}};
global.Image = function () {};
global.fetch = () => Promise.resolve({json: () => Promise.resolve([]), ok: true});
el('view'); el('img');
eval(script);
const at = () => [els.img.offsetWidth, els.view.scrollLeft, els.view.scrollTop];
setZoom(1); const fit = at();
setZoom(2); const twice = at();
setZoom(4); const four = at();
console.log(JSON.stringify({fit, twice, four}));
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_zooming_a_picture_narrower_than_the_view_keeps_its_centre(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(ZOOM_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["fit"] == [700, 0, 0]                      # 700 wide, centred in the 1200-wide view
    assert out["twice"] == [1400, 100, 400]               # the picture's centre (700) at the view's centre (600)
    assert out["four"] == [2800, 800, 1200]


# Back from a blink, the page shows the finding it was made for and keeps the
# queue the reviewer chose whenever that finding is still in it.
RETURN_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const setup = JSON.parse(process.argv[3]);
const els = {};
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() {}, innerHTML: ''});
}
global.document = {getElementById: el, addEventListener() {}, querySelectorAll: () => []};
global.window = {addEventListener() {}};
global.localStorage = {getItem: () => JSON.stringify(setup.stored), setItem() {}};
global.location = {hash: '#' + encodeURIComponent(JSON.stringify(setup.back))};
global.history = {replaceState() {}};
global.Image = function () {};
global.fetch = url => Promise.resolve({json: () => Promise.resolve(setup.items), ok: true});
el('filter').value = 'all'; el('tape').value = '';
eval(script);
setTimeout(() => console.log(JSON.stringify({filter: els.filter.value, tape: els.tape.value,
  title: els.title.textContent, said: els.said.textContent, pos: els.pos.textContent})), 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
@pytest.mark.parametrize("marks,chosen,kept", [(["misaligned"], "open", True),    # a note and misaligned: undecided
                                               (["repair"], "done", True),         # still decided
                                               (["repair"], "open", False)])       # decided now: not in the open queue
def test_back_from_a_blink_the_chosen_queue_is_kept_when_the_finding_is_in_it(tmp_path, marks, chosen, kept):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(RETURN_HARNESS)
    item = lambda key, time, m: {"key": key, "short": "a", "time": time, "action": "repair", "label": "REPAIR",
                                 "what": "w", "details": [], "boxes": ["repair", "recapture", "ignore", "misaligned"],
                                 "marks": m, "note": "blink 2026-09-29: the DVD frame was +2 frame(s) off",
                                 "stills": [], "blinkable": True}
    setup = {"items": [item("k0", "00:01", []), item("k1", "00:02", marks), item("k2", "00:03", ["ignore"])],
             "stored": {"tape": "a", "filter": chosen, "key": "k0"},
             "back": {"key": "k1", "said": "Installed."}}
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js"), json.dumps(setup)],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["title"] == "a  00:02" and out["said"] == "Blink: Installed."
    assert (out["filter"], out["tape"]) == ((chosen, "a") if kept else ("all", ""))


@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_the_pair_is_cut_from_a_still_at_its_display_aspect(tmp_path):
    # The GUI shows the event's frame, DV beside DVD, as large as the screen
    # allows: cut from the still judge_dropouts drew, each picture at 4:3.
    import io, subprocess
    from PIL import Image
    dv = tmp_path / "cap.dv"
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=720x480:rate=30000/1001",
                    "-t", "0.5", "-target", "ntsc-dv", "-an", str(dv)], check=True)
    alone = CLS.write_stills(str(tmp_path / "alone"), 1, "line", str(dv), None, 0.2, 0.0, NTSC, 0.0, 1, (100, 103),
                             ["t"], tile_width=540)
    both = CLS.write_stills(str(tmp_path / "both"), 1, "line", str(dv), str(dv), 0.2, 0.2, NTSC, 0.0, 1, (100, 103),
                            ["t"], tile_width=540)
    for stills, pictures in ((alone, 1), (both, 2)):
        frames = [p for p in stills if not p.endswith("_rows.png")][0]
        pair = Image.open(io.BytesIO(GUI.pair_png(frames, 0.0)))
        w, h = pair.size
        assert h == 1273 and w == pictures * round(h * 4 / 3) + (pictures - 1) * GUI.PAIR_GAP
        # The frames around it, under the still's heading: each strip's five
        # tiles (two either side) at 4:3, without the pair, the DV's row over
        # the DVD's, scaled to the heading's width.
        still = Image.open(frames).convert("RGB")
        around = Image.open(io.BytesIO(GUI.neighbours_png(frames, 0.0))).convert("RGB")
        heading = still.height - (h + (8 + 540 * 2 // 3) * pictures)     # the pair, a strip under it per transfer
        assert around.width == still.width
        assert around.crop((0, 0, still.width, heading)).tobytes() == still.crop((0, 0, still.width, heading)).tobytes()
        tile_h = 540 * 2 // 3
        grid_w = 5 * round(tile_h * 4 / 3) + 4 * GUI.PAIR_GAP
        grid_h = pictures * tile_h + (pictures - 1) * GUI.PAIR_GAP
        assert around.height == heading + GUI.PAIR_GAP + round(grid_h * still.width / grid_w)
        # The rows: the banner kept, the notes under it left to the frames
        # around, the magnified rows whole.
        rows = [p for p in stills if p.endswith("_rows.png")][0]
        full = Image.open(rows).convert("RGB")
        cut = Image.open(io.BytesIO(GUI.rows_png(rows, 0.0))).convert("RGB")
        assert cut.width == full.width and cut.height < full.height
        body = cut.height                                          # no banner drawn: the rows alone
        assert cut.crop((0, cut.height - body, full.width, cut.height)).tobytes() == \
            full.crop((0, full.height - body, full.width, full.height)).tobytes()
        assert (full.height - body - 14) % 26 == 0                 # all of the heading's text lines left out
        # With the action banner, the banner is kept above them.
        banded = CLS.write_stills(str(tmp_path / f"banded{pictures}"), 1, "line", str(dv),
                                  str(dv) if pictures == 2 else None, 0.2, 0.2, NTSC, 0.0, 1, (100, 103), ["t"],
                                  banner="repair", banner_note="fill it", tile_width=540)
        rows = [p for p in banded if p.endswith("_rows.png")][0]
        full = Image.open(rows).convert("RGB")
        cut = Image.open(io.BytesIO(GUI.rows_png(rows, 0.0))).convert("RGB")
        band = CLS.BANNER_HEIGHT
        assert cut.crop((0, 0, full.width, band)).tobytes() == full.crop((0, 0, full.width, band)).tobytes()
        assert cut.height == band + GUI.PAIR_GAP + body
        assert GUI.pair_png(rows, 0.0) is None                     # no pair in it
        assert GUI.neighbours_png(rows, 0.0) is None
        assert GUI.rows_png(frames, 0.0) is None                   # not a rows still: shown whole
    # A long event kept by one of its middle frames: drawn with that frame.
    kept = CLS.write_stills(str(tmp_path / "kept"), 1, "line", str(dv), None, 0.1, 0.0, NTSC, 0.0, 10, (100, 103),
                            ["t"], tile_width=540, keep_frame=4)
    assert len(kept) == 2 and all(os.path.exists(p) for p in kept)


# A finding the comparison left misaligned is blinked, not left: the blink
# settles the alignment, and the rebuild then gives it a verdict.
def test_a_blink_nearby_on_the_same_stretch_settles_a_misaligned_moment():
    base = model((0, 1.0), (1000, 1.0))
    blink = {"secs": 505.0 + 1.0, "offset": 1.0, "saved_by": "blink_compare.sh, m_01",
             "reviewed_at": "2026-09-29T10:00:00Z"}                   # as --install writes it
    doc = dict(base, offset_points=base["offset_points"][:1] + [blink] + base["offset_points"][1:])
    assert CLS.blink_checked(doc, 1, 500.0, NTSC)                        # 5 s away, the same stretch
    assert not CLS.blink_checked(doc, 1, 520.0, NTSC)                    # beyond reach
    assert not CLS.blink_checked(base, 1, 500.0, NTSC)                   # no blink at all
    stepped = dict(doc, offset_points=[{"secs": 0, "offset": 1.0}, {"secs": 498.0, "offset": 1.0},
                                       {"secs": 499.1, "offset": 1.3}, blink, {"secs": 1000, "offset": 1.0}])
    assert not CLS.blink_checked(stepped, 1, 495.0, NTSC)                # a step between: the other stretch


def test_misaligned_findings_are_blinked_and_then_judged_again(tmp_path, monkeypatch):
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    archive = tmp_path / "pair.annotations" / "alignment.json"
    row = plan_row("capture", "00:06:40.000", 11988, "inspect", verdict="misaligned")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    (root / "capture" / "verdicts.json").write_text(json.dumps({
        "alignment": str(working), "archive_alignment": str(archive), "dv_fps": NTSC,
        "alignment_points_judged": json.loads(working.read_text())["offset_points"],
        "results": [{"verdict": "misaligned", "dv_secs": 400.0, "dvd_secs": 401.0}]}))
    REV.write_plan(str(root))
    (pair,) = pairs_of(root)
    spots = BLK.misaligned_spots(str(root), pair, 60)
    assert [(round(r.dv_secs, 1), key) for r, key in spots] == [(400.0, REV.item_key(row))]
    assert spots[0][0].start == pytest.approx(390.0) and spots[0][0].end == pytest.approx(410.0)
    assert REV.tapes_due_rebuild(str(root)) == []
    # A blink measured the alignment 3 s away, at nudge 0 (on the model).
    model = json.loads(working.read_text())
    offset = CLS.offset_for_dv(model, 1, 403.0)
    model["offset_points"].append({"secs": 403.0 + offset, "offset": offset, "saved_by": "blink_compare.sh, m_01",
                                   "reviewed_at": "2026-09-29T10:00:00Z"})
    model["offset_points"].sort(key=lambda p: p["secs"])
    working.write_text(json.dumps(model))
    (pair,) = pairs_of(root)
    assert BLK.misaligned_spots(str(root), pair, 60) == []
    assert REV.tapes_due_rebuild(str(root)) == [("capture", 1)]          # judged again, though nothing moved


def test_the_summary_blinks_misaligned_findings_before_they_are_decided(tmp_path, monkeypatch):
    monkeypatch.setattr(REV, "plan_rows", lambda root, set_aside=None: [])
    monkeypatch.setattr(REV, "pending_alignment_points", lambda root: REV.AlignmentWork(0, 0, 0))
    monkeypatch.setattr(REV, "tapes_due_rebuild", lambda root: [("hi8_a", 1)])
    monkeypatch.setattr(REV, "accepted_alignment_changes", lambda root: [])
    monkeypatch.setitem(sys.modules, "blink_align", SimpleNamespace(
        survey_to_blink=lambda root: {},
        saves_waiting=lambda root: 0, changes_to_blink=lambda root: 0, repairs_to_blink=lambda root: 0, misaligned_to_blink=lambda root: 11))
    text = " ".join(" ".join(REV.next_steps(str(tmp_path))).split())
    assert "Blink the 11 finding(s) the DVD comparison left misaligned" in text
    assert text.index("--misaligned --walk") < text.index("build_hi8_dropout_findings.sh hi8_a")


def test_a_blink_does_not_vouch_across_a_recorded_break_or_while_contested():
    base = model((0, 1.0), (1000, 1.0))
    blink = {"secs": 505.0 + 1.0, "offset": 1.0, "saved_by": "blink_compare.sh, m_01",
             "reviewed_at": "2026-09-29T10:00:00Z"}
    doc = dict(base, offset_points=base["offset_points"][:1] + [blink] + base["offset_points"][1:])
    assert CLS.blink_checked(doc, 1, 500.0, NTSC)
    assert not CLS.blink_checked(doc, 1, 500.0, NTSC, [(501.0, 502.0)])     # a recorded break between
    assert CLS.blink_checked(doc, 1, 500.0, NTSC, [(510.0, 511.0)])         # one beyond it does not matter
    contested = dict(blink, contested_at="2026-09-29T11:00:00Z", contested_by="a later blink")
    doc_c = dict(doc, offset_points=base["offset_points"][:1] + [contested] + base["offset_points"][1:])
    assert not CLS.blink_checked(doc_c, 1, 500.0, NTSC)                     # waits for its own check
    rechecked = dict(contested, blink_confirmed_at="2026-09-29T12:00:00Z")
    doc_r = dict(doc, offset_points=base["offset_points"][:1] + [rechecked] + base["offset_points"][1:])
    assert CLS.blink_checked(doc_r, 1, 500.0, NTSC)


def test_a_misaligned_blink_moves_only_within_its_own_stretch(tmp_path):
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    archive = tmp_path / "pair.annotations" / "alignment.json"
    row = plan_row("capture", "00:06:40.000", 11988, "inspect", verdict="misaligned")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    (root / "capture" / "verdicts.json").write_text(json.dumps({
        "alignment": str(working), "archive_alignment": str(archive), "results": [
            {"verdict": "misaligned", "dv_secs": 400.0},
            {"break": {"dv_between_flat": 5, "dv_last_good": round(404.0 * NTSC), "dv_first_good": round(405.0 * NTSC)}}]}))
    REV.write_plan(str(root))
    (pair,) = pairs_of(root)
    ((region, key),) = BLK.misaligned_spots(str(root), pair, 60)
    assert region.start == pytest.approx(390.0) and region.end == pytest.approx(404.0, abs=0.05)   # stops at the break


def test_a_moved_blink_keeps_the_finding_it_was_made_for(tmp_path, monkeypatch):
    monkeypatch.setattr(BLK, "motion", lambda pair, t, frames: 3.0 if 405.0 <= t < 408.0 else 0.2)
    pair = spliced_pair()
    region = BLK.spot(pair, 400.0, 30)._replace(start=390.0, end=410.0, note="misaligned: rows 10-12")
    out = tmp_path / "walk"
    write_strip(out / "t_mis", False)
    (out / "regions.tsv").write_text(BLK.REGIONS_HEADER)
    key = "a  00:06:40.000  line rows 10-12 (1 frame(s))"
    w = BLK.Walk(str(out), [(pair, 1, region, "t_mis")], 30, {"t_mis": key})
    w.move(0)
    moved = w.plan[0][3]
    assert moved != "t_mis" and w.items[moved] == key
    assert BLK.blink_item(str(out / moved)) == key                       # regions.tsv carries it for the install


def test_only_a_save_install_would_take_holds_back_a_misaligned_blink(tmp_path, monkeypatch):
    # The misaligned queue and the install count read the same saves: a walk
    # save with the wrong files is neither waiting nor settling; a valid Save
    # Offset download is both.
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    archive = tmp_path / "pair.annotations" / "alignment.json"
    row = plan_row("capture", "00:06:40.000", 11988, "inspect", verdict="misaligned")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    (root / "capture" / "verdicts.json").write_text(json.dumps({
        "alignment": str(working), "archive_alignment": str(archive), "results": [{"verdict": "misaligned",
                                                                                   "dv_secs": 400.0}]}))
    REV.write_plan(str(root))
    pairs = pairs_of(root)
    monkeypatch.setattr(BLK, "every_pair", lambda root: pairs)
    run = root / "blinks" / "w"
    (run / "m_01").mkdir(parents=True)
    region = BLK.spot(pairs[0], 400.0, 60)
    (run / "regions.tsv").write_text(BLK.REGIONS_HEADER + BLK.regions_row(pairs[0], 1, region, "m_01", REV.item_key(row)))
    downloads = tmp_path / "Downloads"
    downloads.mkdir()
    save = {"aligned_by": "blink_compare.sh", "aligned_at": "2026-09-29T10:00:00Z", "survey_dir": str(run / "m_01"),
            "aligned_at_secs": round(region.left_secs, 3), "offset": round(region.new_offset, 6)}
    counts = lambda: (BLK.saves_waiting(str(root), str(downloads)),
                      BLK.misaligned_to_blink(str(root), downloads=str(downloads)))
    assert counts() == (0, 1)
    (run / "m_01" / "pending_offset_a.json").write_text(json.dumps(dict(save, left_file="dvd.mpg",
                                                                        right_file="another.dv")))
    assert counts() == (0, 1)                               # --install refuses it: still to blink
    (run / "m_01" / "pending_offset_a.json").unlink()
    (downloads / "alignment.json").write_text(json.dumps(dict(save, left_file="dvd.mpg", right_file="capture.dv")))
    assert counts() == (1, 0)                               # a download --install takes: waiting, not asked again


# A DVD frame read must not depend on what was read before it. An MPEG seek
# drops every frame before the next I-frame it can decode from, so a read that
# seeks just before the moment can come back a GOP late, and a window decoded
# for an earlier read from an earlier seek point used to answer the same
# request with the right frame instead. Every read now comes from one seek
# point fixed by the moment, far enough back to have settled: the same frames
# alone or after any other read, and the frames a decode of the whole file has.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make an MPEG")
def test_a_dvd_read_is_the_same_whatever_was_read_before(tmp_path):
    import re
    import subprocess
    import frame_access as fa
    mpg = str(tmp_path / "gop15.mpg")
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
                    "-i", "testsrc2=size=160x120:rate=30000/1001", "-t", "6",
                    "-c:v", "mpeg2video", "-g", "15", "-bf", "2", "-f", "mpeg", mpg], check=True)
    whole = subprocess.run(["ffmpeg", "-nostdin", "-v", "info", "-copyts", "-i", mpg, "-an",
                            "-vf", "showinfo,scale=16:12", "-pix_fmt", "gray", "-f", "rawvideo", "-"],
                           capture_output=True)
    pts = [float(x) for x in re.findall(r"pts_time:([0-9.]+)", whole.stderr.decode())]
    frames = [whole.stdout[k * 192:(k + 1) * 192] for k in range(len(pts))]

    def truth(x, n):
        k = next(i for i, t in enumerate(pts) if t >= x)
        return b"".join(frames[k:k + n])

    # The fixture does what a DVD does: a seek to 2.7 s (3.2 s once the start
    # time is added) returns nothing before 3.5 s, so a read for 3.1 s from it
    # would come back late.
    late = subprocess.run(["ffmpeg", "-nostdin", "-v", "info", "-ss", "2.7", "-copyts", "-i", mpg, "-an",
                           "-vf", "showinfo", "-frames:v", "1", "-f", "null", "-"], capture_output=True)
    assert float(re.search(r"pts_time:([0-9.]+)", late.stderr.decode()).group(1)) > 3.4

    for x in (0.6, 2.2, 3.1, 3.6, 4.9):
        answers = set()
        for before in (None, 1.2, 2.2, 3.3, 5.0):
            fa._dvd_windows.clear()          # a fresh reader: nothing read before
            fa._dvd_windows_bytes = 0
            fa._decoded.clear()
            fa._decoded_bytes = 0
            if before is not None:
                fa.dvd_select(mpg, f"{before:.4f}", 1, (16, 12))
            answers.add(fa.dvd_select(mpg, f"{x:.4f}", 3, (16, 12)))
        assert answers == {truth(x, 3)}, x


# A pass that fails, or stops short of the end of a raw DV file while ffmpeg
# says all is well, must stop the scan: read as normal, it would record no
# events for the frames it never read, or put every later event on the wrong
# frame. A stand-in ffmpeg plays each failure; the real ffprobe still shows
# the file to be raw DV of 30 frames.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_a_failed_or_short_detector_pass_stops_the_scan(tmp_path, monkeypatch):
    import shutil
    import subprocess
    dv = tmp_path / "cap.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
                    "-i", "testsrc2=size=720x480:rate=30000/1001", "-t", "1",
                    "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-f", "dv", str(dv)], check=True)
    fps = 30000 / 1001
    assert DET.expected_frames(str(dv), None, None, fps) == 30
    assert DET.expected_frames(str(dv), "00:00:00.5", None, fps) is None          # part of a file: unknown
    # A raw DV whose last frame lost a byte: ffmpeg decodes what is left as a
    # 30th frame and exits 0, so only the file's size can tell.
    cut = tmp_path / "cut.dv"
    cut.write_bytes(dv.read_bytes()[:-1])
    with pytest.raises(DET.PassFailed, match="cut off"):
        DET.run_signalstats(str(cut), None, None, fps, progress_interval=10**9)
    # A full scan as the findings build runs it, with every frame's figures:
    # it succeeds on the whole file, and stops -- publishing no events -- when
    # the row-band pass alone fails.
    real = shutil.which("ffmpeg")
    scan = [sys.executable, str(HERE / "detect_dropouts.py"), str(dv), "--lines", "--rows", "20", "--row-floor",
            "15", "--row-ratio", "3.0", "--row-jump", "4.5", "--no-view-script"]
    ok = subprocess.run(scan + ["--series", str(tmp_path / "s1"), "--events-json", str(tmp_path / "e1.json")],
                        capture_output=True, text=True)
    assert ok.returncode == 0 and (tmp_path / "e1.json").exists(), ok.stderr[-1500:]
    fake = tmp_path / "bin"
    fake.mkdir()
    monkeypatch.setenv("PATH", f"{fake}{os.pathsep}{os.environ['PATH']}")
    (fake / "ffmpeg").write_text(f'#!/bin/sh\ncase "$*" in *split=20*) echo "band pass broken" >&2; exit 1;; esac\n'
                                 f'exec {real} "$@"\n')
    (fake / "ffmpeg").chmod(0o755)
    bad = subprocess.run(scan + ["--series", str(tmp_path / "s2"), "--events-json", str(tmp_path / "e2.json")],
                         capture_output=True, text=True)
    assert bad.returncode == 1 and "row-band signalstats pass" in bad.stderr, bad.stderr[-1500:]
    assert not (tmp_path / "e2.json").exists()
    stats = "".join(f"frame:{k} pts:{k} pts_time:{k / fps:.6f}\\nlavfi.signalstats.YAVG=100.0\\n"
                    f"lavfi.signalstats.YDIF=1.0\\n" for k in range(30))

    def play(frames_out: str, status: int):
        (fake / "ffmpeg").write_text(f"#!/bin/sh\n{frames_out}\necho 'stand-in failure' >&2\nexit {status}\n")
        (fake / "ffmpeg").chmod(0o755)

    def line_scan():
        return DET.run_line_scan(str(dv), None, None, fps, 720, 480, 8, 4.0, 10.0, 4.0, 10.0, 3.0, 40, False,
                                 progress_interval=10**9)

    play(f"printf '{stats}'", 0)
    assert len(DET.run_signalstats(str(dv), None, None, fps, progress_interval=10**9)[0]) == 30
    play(f"printf '{stats}'", 1)                                                    # every frame, then a failure
    with pytest.raises(DET.PassFailed, match="status 1"):
        DET.run_signalstats(str(dv), None, None, fps, progress_interval=10**9)
    play(f"printf '{stats}' | head -n 87", 0)                                       # 29 frames, status 0
    with pytest.raises(DET.PassFailed, match="read 29 of the 30"):
        DET.run_signalstats(str(dv), None, None, fps, progress_interval=10**9)

    frame = 720 * 480 * 3
    play(f"head -c {30 * frame} /dev/zero", 0)
    assert line_scan() == []
    play(f"head -c {29 * frame} /dev/zero", 0)
    with pytest.raises(DET.PassFailed, match="read 29 of the 30"):
        line_scan()
    play(f"head -c {29 * frame + 1000} /dev/zero", 0)                               # a frame cut off
    with pytest.raises(DET.PassFailed, match="ended after 1000"):
        line_scan()
    play(f"head -c {30 * frame} /dev/zero", 1)
    with pytest.raises(DET.PassFailed, match="status 1"):
        line_scan()
    assert shutil.which("ffmpeg") == str(fake / "ffmpeg")


# A capture ffmpeg reports decode errors for -- over a megabyte of messages
# for ten seconds of damaged frames -- must not stop a pass: messages read
# only at the end would fill their pipe, and ffmpeg and the pass would each
# wait on the other for ever.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_the_band_passes_finish_on_a_capture_ffmpeg_reports_errors_for(tmp_path):
    import subprocess
    dv = tmp_path / "damaged.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
                    "-i", "testsrc2=size=720x480:rate=30000/1001", "-t", "4",
                    "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-f", "dv", str(dv)], check=True)
    data = bytearray(dv.read_bytes())
    for f in range(len(data) // 120000):
        for k in range(40):                                  # scribble over the video blocks of every frame
            off = f * 120000 + 4800 + k * 1200 + 20
            data[off:off + 40] = b"\xff" * 40
    dv.write_bytes(bytes(data))
    errors = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(dv), "-f", "null", "-"],
                            capture_output=True).stderr
    assert len(errors) > 1 << 16                             # more than a pipe holds
    code = (f"import sys; sys.path.insert(0, {str(HERE)!r}); import detect_dropouts as d; fps = 30000 / 1001\n"
            f"a = d.run_signalstats_bands({str(dv)!r}, None, None, 720, 23, 20, fps, progress_interval=10**9)\n"
            f"b = d.run_field_disparity_bands({str(dv)!r}, None, None, 720, 480, 23, 20, fps, progress_interval=10**9)\n"
            f"c = d.run_sobel_bands({str(dv)!r}, None, None, 720, 23, 20, fps, progress_interval=10**9)\n"
            f"print(len(a[0]), len(c[0]), bool(b))\n")
    r = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=120)
    assert r.returncode == 0, r.stderr[-1500:]
    bands, sobel, field = r.stdout.split()
    assert int(bands) >= 119 and int(sobel) >= 119 and field == "True"


# No ffmpeg a detector pass starts reads its input: ffmpeg takes what it reads
# there as keystrokes (h dumps every packet in hex, + raises the log level, q
# stops it), and a scan run from a loop or a terminal hands it whatever is
# there -- one read a tape list, dumped gigabytes and crawled.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_no_detector_pass_lets_ffmpeg_read_its_input(tmp_path, monkeypatch):
    import subprocess
    dv = tmp_path / "cap.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi",
                    "-i", "testsrc2=size=720x480:rate=30000/1001", "-t", "1",
                    "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-f", "dv", str(dv)], check=True)
    started = []

    class Started(Exception):
        pass

    def record(cmd, *args, **kwargs):
        started.append(list(cmd))
        raise Started
    monkeypatch.setattr(DET.subprocess, "Popen", record)
    fps, d = 30000 / 1001, str(dv)
    for run in (lambda: DET.run_signalstats(d, None, None, fps, progress_interval=10**9),
                lambda: DET.run_signalstats_bands(d, None, None, 720, 23, 20, fps, progress_interval=10**9),
                lambda: DET.run_field_disparity_bands(d, None, None, 720, 480, 23, 20, fps, progress_interval=10**9),
                lambda: DET.run_sobel_bands(d, None, None, 720, 23, 20, fps, progress_interval=10**9),
                lambda: DET.run_line_scan(d, None, None, fps, 720, 480, 8, 4.0, 10.0, 4.0, 10.0, 3.0, 40, False,
                                          progress_interval=10**9)):
        with pytest.raises(Started):
            run()
    assert len(started) == 5
    assert all(c[0] == "ffmpeg" and "-nostdin" in c for c in started), [c[:3] for c in started]


# A review's decisions are written out from the tree they were made on --
# reading it only -- and a later build is compared with them: a decided item
# whose proposal or verdict changed, one the build no longer finds, and a new
# item proposing something are each reported; an item decided against an
# unchanged proposal is as before.
def test_a_build_is_checked_against_recorded_decisions(tmp_path):
    import os
    spec = importlib.util.spec_from_file_location("decision_record", HERE / "decision_record.py")
    DR = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(DR)
    tape = "hi8_T"

    def finding(index, action, verdict, frame, kind="line", rows="100-101", frames="1"):
        secs = frame / (30000 / 1001)
        return {"index": str(index), "action": action, "verdict": verdict, "review": "",
                "dv_time": f"00:00:{secs:06.3f}", "dv_frame": str(frame), "frames": frames, "type": kind,
                "field": "", "rows": rows, "severity": "1", "dvd_time": "", "source": "full scan",
                "donor": "", "command": "", "stills": f"s{index}.png"}

    def tree(root, rows, decisions):
        os.makedirs(root / tape)
        REV.write_findings(str(root / tape / "findings.tsv"), ["# findings\n"], rows)
        plan = [f"## Tape {tape[4:]} -- {len(rows)}", ""]
        for r in rows:
            r = dict(r, tape=tape)
            marks = decisions.get(r["index"], ())
            plan += [f"- {REV.item_key(r)} -- [s]({r['stills']})",
                     REV.decide_block(REV.decide_actions(r), REV.Decision(tuple(marks), ""))[0], "  - note:"]
        write_plans(root, "\n".join(plan) + "\n", "# nothing\n")

    old = [finding(1, "repair", "on DVD", 100), finding(2, "inspect", "inconclusive", 200),
           finding(3, "recapture", "DV only", 300), finding(4, "inspect", "inconclusive", 400)]
    tree(tmp_path / "old", old, {"1": ["ignore"], "2": ["recapture"], "3": ["recapture"], "4": ["repair"]})
    before = {p: p.read_bytes() for p in (tmp_path / "old").rglob("*") if p.is_file()}
    record = tmp_path / "record" / "decisions.tsv"
    assert DR.main(["snapshot", "--root", str(tmp_path / "old"), "--out", str(record)]) == 0
    assert {p: p.read_bytes() for p in (tmp_path / "old").rglob("*") if p.is_file()} == before
    assert [(r["decision"], r["proposed"]) for r in DR.read_record(str(record))] == \
        [("ignore", "repair"), ("recapture", "inspect"), ("recapture", "recapture"), ("repair", "inspect")]
    with pytest.raises(SystemExit):                               # never into the tree it reads
        DR.main(["snapshot", "--root", str(tmp_path / "old"), "--out", str(tmp_path / "old" / "d.tsv")])
    assert DR.main(["compare", "--record", str(record), "--root", str(tmp_path / "old"),
                    "--report", str(tmp_path / "same.md")]) == 0

    new = [finding(1, "repair", "on DVD", 100),                   # as before: you overrode it
           finding(2, "recapture", "DV only", 201),               # now proposes what you decided
           finding(3, "repair", "on DVD", 300),                   # now proposes something else
           finding(5, "inspect", "inconclusive", 400, kind="spike", rows=""),   # 4 found as another kind
           finding(6, "inspect", "inconclusive", 900)]            # never decided
    tree(tmp_path / "new", new, {})
    diff = DR.compare(DR.read_record(str(record)), REV.plan_rows(str(tmp_path / "new")))
    assert [e["dv_frame"] for e, _, _ in diff["overruled"]] == ["100"]
    assert [(e["dv_frame"], r["action"], how) for e, r, how in diff["changed"]] == \
        [("200", "recapture", "within 2 frames"), ("300", "repair", "same item")]
    assert [(e["dv_frame"], "spike" in how) for e, _, how in diff["lost"]] == [("400", True)]
    assert [r["dv_frame"] for _, r, _ in diff["new"]] == ["400", "900"]
    out = tmp_path / "check.md"
    assert DR.main(["compare", "--record", str(record), "--root", str(tmp_path / "new"), "--report", str(out)]) == 1
    text = out.read_text()
    assert "agrees with your decision" in text and "differs from your decision" in text
    assert "## Decided, not found by this build (1)" in text and "on these frames now:" in text
    assert "- 2 finding(s) proposing something the record holds no decision for: 0 decided since, 2 not yet" in text


# A verdict whose measurement a failed read cut short -- an exception, or an
# ffmpeg that exited non-zero inside the frame reader without one -- is
# saved as not measured, and is measured again next time rather than lent;
# the failed decode is not kept, so the next read tries again.
def test_a_verdict_a_failed_read_cut_short_is_not_reused(tmp_path):
    import frame_access as fa
    run = {"model": {"offset_points": [], "offset": 1.0}, "recorded": [], "declined": []}
    assert CLS.may_reuse({"verdict": "DV only", "measured": True}, run, run, +1, 200.0, 201.0)
    assert not CLS.may_reuse({"verdict": "inconclusive", "measured": False}, run, run, +1, 200.0, 201.0)
    assert not CLS.may_reuse({"verdict": "DV only"}, run, run, +1, 200.0, 201.0)       # saved before the flag
    assert not CLS.may_reuse(None, run, run, +1, 200.0, 201.0)
    assert "measured" in CLS.JUDGED_FIELDS                                            # carried when lent
    src = tmp_path / "x.bin"
    src.write_bytes(b"x")
    fa.take_failures()
    cmd = [sys.executable, "-c", "import sys, pathlib; p = pathlib.Path(sys.argv[1]); "
           "n = int(p.read_text() or 0) if p.exists() else 0; p.write_text(str(n + 1)); sys.exit(1 if n == 0 else 0)",
           str(tmp_path / "count")]
    with pytest.raises(fa.ReadFailed):                                                # its output is not returned
        fa.decode(cmd, str(src))
    assert fa.take_failures() == 1
    assert fa.decode(cmd, str(src)).returncode == 0 and fa.take_failures() == 0     # run again, not the cached failure
    assert fa.decode(cmd, str(src)).returncode == 0 and (tmp_path / "count").read_text() == "2"   # a success is kept


def blank_tape(tmp_path):
    """90 frames of moving picture with five black frames from frame 50 --
    on the tape, so in both transfers: a raw DV capture, an MPEG-2 "DVD" of
    the same pictures, their alignment, and the events JSON of the blank."""
    import subprocess
    fps = 30000 / 1001
    W, H = 720, 480
    fs = W * H * 3 // 2
    src = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                          "testsrc2=size=720x480:rate=30000/1001", "-frames:v", "90", "-pix_fmt", "yuv411p",
                          "-f", "rawvideo", "-"], capture_output=True, check=True).stdout
    raw = bytearray(src)
    for f in range(50, 55):
        raw[f * fs:f * fs + W * H] = bytes([16]) * (W * H)
    (tmp_path / "bad.yuv").write_bytes(bytes(raw))
    dv, dvd = tmp_path / "bad.dv", tmp_path / "dvd.mpg"
    common = ["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv411p", "-s", "720x480",
              "-r", "30000/1001", "-i", str(tmp_path / "bad.yuv")]
    subprocess.run(common + ["-c:v", "dvvideo", "-f", "rawvideo", str(dv)], check=True)
    subprocess.run(common + ["-c:v", "mpeg2video", "-q:v", "2", "-an", "-f", "mpeg", str(dvd)], check=True)
    (tmp_path / "align.json").write_text(json.dumps({"left_file": str(dvd), "right_file": str(dv), "offset": 0.0}))
    (tmp_path / "events.json").write_text(json.dumps({"input": str(dv), "fps": fps, "row_crop_bottom": 8, "events": [
        {"type": "blank", "start_secs": 50 / fps, "end_secs": 55 / fps, "start_frame": 50, "end_frame": 54,
         "frame_count": 5, "peak_value": 16.0, "min_value": 16.0}]}))
    return dv, dvd


def failing_ffmpeg(tmp_path, monkeypatch, when: str):
    """Put a stand-in ffmpeg first on PATH: it runs the real one -- so what it
    writes is right -- and then exits 1 when its arguments contain `when`."""
    import shutil
    fake = tmp_path / "bin"
    # The real one, never an earlier stand-in: one that ran itself would
    # recurse without end.
    real = shutil.which("ffmpeg", path=os.pathsep.join(
        d for d in os.environ["PATH"].split(os.pathsep) if os.path.abspath(d) != str(fake)))
    fake.mkdir(exist_ok=True)
    (fake / "ffmpeg").write_text(f'#!/bin/sh\n"{real}" "$@"\nstatus=$?\n'
                                 f'case "$*" in *{when}*) exit 1;; esac\nexit $status\n')
    (fake / "ffmpeg").chmod(0o755)
    monkeypatch.setenv("PATH", f"{fake}{os.pathsep}{os.environ['PATH']}")


# A failed DVD read decides nothing. A stand-in ffmpeg runs the real one --
# so every frame it writes is right -- and then exits 1 for every read of
# the DVD: the read raises rather than returning those frames, and the judge
# reports the event inconclusive, not measured, with no anchor or point it
# would add to the alignment. Judged with the real ffmpeg, the same event is
# on the DVD.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV and an MPEG")
def test_a_failed_dvd_read_makes_the_verdict_inconclusive(tmp_path, monkeypatch):
    import subprocess
    import frame_access as fa
    fps = 30000 / 1001
    dv, dvd = blank_tape(tmp_path)

    def judge(name):
        out = subprocess.run([sys.executable, str(HERE / "judge_dropouts.py"), "--events", str(tmp_path / "events.json"),
                              "--alignment", str(tmp_path / "align.json"), "--json", str(tmp_path / f"{name}.json"),
                              "--alignment-out", str(tmp_path / f"{name}_align.json")],
                             capture_output=True, text=True)
        assert out.returncode == 0, out.stdout[-1500:] + out.stderr[-1500:]
        return json.loads((tmp_path / f"{name}.json").read_text()), out.stdout

    good, _ = judge("good")
    assert [(r["verdict"], r["measured"]) for r in good["results"]] == [("on DVD", True)]
    assert good["recorded_breaks"] and good["results"][0]["break"]          # what a failed read must not add
    # The sides the picture check held on are kept with the verdict.
    assert (good["results"][0]["alignment"], good["results"][0]["alignment_held"]) == ("ok", ["before", "after"])

    # A DVD that cannot be read at all: the judge cannot tell what it covers,
    # so it stops with nothing written.
    failing_ffmpeg(tmp_path, monkeypatch, dvd.name)
    stopped = subprocess.run([sys.executable, str(HERE / "judge_dropouts.py"), "--events", str(tmp_path / "events.json"),
                              "--alignment", str(tmp_path / "align.json"), "--json", str(tmp_path / "stopped.json")],
                             capture_output=True, text=True)
    assert stopped.returncode != 0 and not (tmp_path / "stopped.json").exists()
    # Its frames failing to read while the events are judged: every decode
    # of the DVD's pictures exits 1, after writing them.
    failing_ffmpeg(tmp_path, monkeypatch, f"{dvd.name}*rawvideo")
    # The reviewer's case: one whole frame written, then a failed exit.
    fa.take_failures()
    with pytest.raises(fa.ReadFailed):
        fa.dvd_select(str(dvd), f"{1.0 + fa.start_time(str(dvd)):.4f}", 1, (16, 12), fps)
    assert fa.take_failures() >= 1
    bad, log = judge("bad")
    r = bad["results"][0]
    assert (r["verdict"], r["measured"], r["match"], r["break"]) == ("inconclusive", False, None, None), log
    assert not bad.get("alignment_points_added") and bad.get("recorded_breaks") == []


# A verdict lent by the last run keeps everything it was judged with: the
# sides the alignment check held on included, which blink_align reads to
# decide whether a decided finding needs a blink.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV and an MPEG")
def test_a_reused_verdict_keeps_the_sides_its_alignment_held_on(tmp_path):
    import subprocess
    blank_tape(tmp_path)

    def judge(name, *more):
        out = subprocess.run([sys.executable, str(HERE / "judge_dropouts.py"), "--events", str(tmp_path / "events.json"),
                              "--alignment", str(tmp_path / "align.json"), "--json", str(tmp_path / f"{name}.json"),
                              "--stills", str(tmp_path / name), *more], capture_output=True, text=True)
        assert out.returncode == 0, out.stdout[-1500:] + out.stderr[-1500:]
        return json.loads((tmp_path / f"{name}.json").read_text())["results"], out.stdout

    fresh, _ = judge("fresh")
    lent, log = judge("lent", "--previous", str(tmp_path / "fresh.json"))
    assert "Reused:    1 of 1 verdict(s)" in log
    assert [r["alignment_held"] for r in lent] == [r["alignment_held"] for r in fresh] == [["before", "after"]]


# A still is only what a command that succeeded drew. An ffmpeg that writes
# its output and then fails leaves nothing behind -- neither its own file nor
# one from before -- and the judge's still drawer reports it and lists no
# still, so the next run draws it again.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to draw a still")
def test_a_still_a_failed_command_drew_is_not_kept(tmp_path, monkeypatch):
    import subprocess
    import frame_access as fa
    tile, out = tmp_path / "tile.png", tmp_path / "still.png"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=red:s=64x48",
                    "-frames:v", "1", str(tile)], check=True)
    assert fa.compose_png(str(out), ("v", [str(tile), str(tile)])) and out.exists()
    failing_ffmpeg(tmp_path, monkeypatch, "vstack")
    with pytest.raises(fa.ReadFailed):
        fa.compose_png(str(out), ("v", [str(tile), str(tile)]))
    assert not out.exists() and tile.exists()                     # neither this run's nor the earlier one

    dv, _ = blank_tape(tmp_path)
    failing_ffmpeg(tmp_path, monkeypatch, "-filter_complex")      # every still command fails
    got = CLS.write_stills(str(tmp_path / "stills"), 1, "blank", str(dv), None, 50 / (30000 / 1001), 0.0,
                           30000 / 1001, 0.0, 5, None, ["a title"])
    assert got == [] and not list((tmp_path / "stills").glob("*.png"))


# The image helpers a still is built from fail the same way: an ffmpeg that
# writes its image and then exits 1 leaves nothing -- neither its output nor
# what was there before -- and raises. A reused still whose banner cannot be
# repainted to the action now proposed is not carried over under the old
# one: the copies go, and the stills are drawn afresh.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to draw a still")
def test_a_failed_banner_or_helper_image_is_not_kept(tmp_path, monkeypatch):
    import frame_access as fa
    import numpy as np
    old = tmp_path / "old"
    old.mkdir()
    still = old / "e_line.png"
    assert CLS.title_png(str(still), 320, ["a title"], "repair", "on the tape")
    before = still.read_bytes()
    gap = tmp_path / "gap.png"
    gap.write_bytes(b"left over from an earlier run")
    failing_ffmpeg(tmp_path, monkeypatch, ".png")
    with pytest.raises(fa.ReadFailed):
        CLS.png_from_gray(str(gap), np.full((8, 64), 0x60, dtype=np.uint8))
    assert not gap.exists()
    with pytest.raises(fa.ReadFailed):
        CLS.rebanner(str(still), "recapture", "DV only")
    assert still.read_bytes() == before and not (old / "e_line.png.rebanner.png").exists()
    new = tmp_path / "new"
    assert CLS.copy_stills([str(still)], str(new), "recapture", "DV only") == []
    assert not (new / "e_line.png").exists() and still.read_bytes() == before
    # A still already in the folder it is carried into is its own
    # destination: a failed repaint leaves it there, as it was.
    assert CLS.copy_stills([str(still)], str(old), "recapture", "DV only") == []
    assert still.read_bytes() == before and sorted(p.name for p in old.iterdir()) == ["e_line.png"]


# When a donor changes a finding's action after its stills were drawn, a
# still whose banner cannot be repainted is removed and no longer listed,
# rather than kept under the old action.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to draw a still")
def test_a_still_whose_banner_cannot_follow_the_donor_is_dropped(tmp_path, monkeypatch):
    for name in ("e_line.png", "e_line_rows.png"):
        assert CLS.title_png(str(tmp_path / name), 320, ["a title"], "recapture", "DV only")
    row = {"stills": "e_line.png;e_line_rows.png"}
    r = {"stills": ["e_line.png", "e_line_rows.png"]}
    REV.repaint_banners(str(tmp_path), row, r, "splice", "the donor is clean here")
    assert row["stills"] == "e_line.png;e_line_rows.png"                         # repainted, kept
    failing_ffmpeg(tmp_path, monkeypatch, "e_line_rows.png")
    REV.repaint_banners(str(tmp_path), row, r, "recapture", "the donor is damaged too")
    assert row["stills"] == "e_line.png" and r["stills"] == ["e_line.png"]
    assert (tmp_path / "e_line.png").exists() and not (tmp_path / "e_line_rows.png").exists()


# Carried-over stills are put in place as a set: when the second of two
# repaints fails, the first source is untouched as well, and once the
# repaints succeed each destination holds its repainted copy.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to draw a still")
def test_carried_stills_are_repainted_as_a_set(tmp_path, monkeypatch):
    old = tmp_path / "old"
    old.mkdir()
    stills = [old / "e_line.png", old / "e_line_rows.png"]
    for p in stills:
        assert CLS.title_png(str(p), 320, ["a title"], "repair", "on the tape")
    before = [p.read_bytes() for p in stills]
    assert CLS.copy_stills([str(p) for p in stills], str(old), "recapture", "DV only") == [str(p) for p in stills]
    repainted = [p.read_bytes() for p in stills]
    assert repainted != before and sorted(p.name for p in old.iterdir()) == ["e_line.png", "e_line_rows.png"]
    failing_ffmpeg(tmp_path, monkeypatch, "e_line_rows.png")
    assert CLS.copy_stills([str(p) for p in stills], str(old), "repair", "on the tape") == []
    assert [p.read_bytes() for p in stills] == repainted
    assert sorted(p.name for p in old.iterdir()) == ["e_line.png", "e_line_rows.png"]


# Every decision -- an ignore as much as a repair -- follows its event from
# build to build, whatever the item now says: a rebuild that finds the event
# a few rows wider and a frame earlier writes a different item, and one that
# does not find it at all leaves it out of the plan until a later build finds
# it again. A decision cleared in the plan stays cleared.
def test_every_decision_follows_its_event_across_rebuilds(tmp_path):
    root = tmp_path / "review"
    tape = root / "hi8_a"
    tape.mkdir(parents=True)

    def build(rows):
        # As the build does: the decisions go into the ledger while the old
        # findings are still in place, then the new findings replace them.
        REV.record_plan_decisions(str(root))
        REV.write_findings(str(tape / "findings.tsv"), [],
                           [{k: v for k, v in r.items() if k not in ("tape", "sev")} for r in rows])
        REV.write_plan(str(root))
        return REV.plan_decisions(str(root / "REVIEW_PLAN.md"))

    wide = plan_row("hi8_a", "00:10:00.000", 17982, "repair")
    gone = plan_row("hi8_a", "00:20:00.000", 35964, "inspect", verdict="inconclusive")
    plan = str(root / "REVIEW_PLAN.md")
    build([wide, gone])
    for r, dec in ((wide, REV.Decision(("ignore",), "a moving edge")), (gone, REV.Decision(("misaligned",), ""))):
        assert REV.set_decision(plan, REV.item_key(r), dec)           # as the GUI saves it
    # Rebuilt: the first event two rows wider and a frame earlier, the second not found.
    moved = dict(wide, dv_time="00:09:59.967", dv_frame="17981", rows="10-14")
    got = build([moved])
    assert got == {REV.item_key(moved): REV.Decision(("ignore",), "a moving edge")}
    # Found again by a later build: its decision is back.
    got = build([moved, gone])
    assert got[REV.item_key(gone)] == REV.Decision(("misaligned",), "")
    # Cleared in the plan: cleared for good, not brought back from the ledger.
    assert REV.set_decision(plan, REV.item_key(moved), REV.Decision((), ""))
    got = build([moved, gone])
    assert REV.item_key(moved) not in got and REV.item_key(gone) in got
    # The ledger keeps an item's key exactly, double spaces and all.
    assert {e["key"] for e in REV.read_review_ledger(str(root))} == {REV.item_key(gone)}


# A restored decision is on the plan after the next write, even for an item
# listed with the same text and no decision: nothing showed it there to be
# cleared. Once the plan has shown it, clearing it withdraws it.
def test_a_restored_decision_reaches_the_plan_and_can_then_be_cleared(tmp_path):
    spec = importlib.util.spec_from_file_location("decision_record", HERE / "decision_record.py")
    DR = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(DR)
    root = tmp_path / "review"
    tape = root / "hi8_a"
    tape.mkdir(parents=True)
    row = plan_row("hi8_a", "00:10:00.000", 17982, "repair")
    REV.write_findings(str(tape / "findings.tsv"), [], [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    REV.write_plan(str(root))
    key, plan = REV.item_key(row), str(root / "REVIEW_PLAN.md")
    assert key not in REV.plan_decisions(plan)                          # listed, undecided
    record = tmp_path / "record.tsv"
    DR.write_record(str(record), str(tmp_path / "elsewhere"),
                    [DR.record_row(str(root), key, row, "ignore", "a moving edge", "plan")])
    assert DR.main(["restore", "--record", str(record), "--root", str(root)]) == 0
    assert [e["key"] for e in REV.read_review_ledger(str(root))] == [key]
    REV.write_plan(str(root))
    assert REV.plan_decisions(plan)[key] == REV.Decision(("ignore",), "a moving edge")
    REV.write_plan(str(root))                                           # and it stays
    assert REV.plan_decisions(plan)[key] == REV.Decision(("ignore",), "a moving edge")
    assert REV.set_decision(plan, key, REV.Decision((), ""))            # cleared on the review page
    REV.write_plan(str(root))
    assert key not in REV.plan_decisions(plan) and REV.read_review_ledger(str(root)) == []


# A decision carried to a moved event answers to the moved item's key at
# once: cleared there before anything else is written, it stays cleared.
def test_a_decision_carried_to_a_moved_event_can_be_cleared_at_once(tmp_path):
    root = tmp_path / "review"
    tape = root / "hi8_a"
    tape.mkdir(parents=True)
    plan = str(root / "REVIEW_PLAN.md")

    def build(rows):
        REV.record_plan_decisions(str(root))
        REV.write_findings(str(tape / "findings.tsv"), [],
                           [{k: v for k, v in r.items() if k not in ("tape", "sev")} for r in rows])
        REV.write_plan(str(root))
        return REV.plan_decisions(plan)

    row = plan_row("hi8_a", "00:10:00.000", 17982, "repair")
    build([row])
    assert REV.set_decision(plan, REV.item_key(row), REV.Decision(("ignore",), ""))
    moved = dict(row, dv_time="00:09:59.967", dv_frame="17981", rows="10-14")
    assert REV.item_key(moved) in build([moved])                      # carried to the moved item
    assert REV.set_decision(plan, REV.item_key(moved), REV.Decision((), ""))
    assert build([moved]) == {}


# A blink of a finding is centred on the frame its stills show large beside
# the DVD -- the event's worst -- not on the event's first frame, so the
# blink's centre pair is the frame that was judged. A finding built before
# that frame was recorded is blinked at its first frame, as before.
def test_a_finding_is_blinked_at_the_frame_its_stills_show():
    pair = spliced_pair()
    first = {"dv_time": "02:03:08.548", "dv_frame": "221435", "shown_frame": "221436"}
    assert BLK.finding_moment(pair, first) == pytest.approx(221436 / pair.fps)
    assert BLK.finding_moment(pair, dict(first, shown_frame="")) == pytest.approx(BLK.parse_time("02:03:08.548"))
    assert BLK.finding_moment(pair, {"dv_time": "02:03:08.548"}) == pytest.approx(BLK.parse_time("02:03:08.548"))


# The frame shown large is the event's least like the good pictures either
# side: of a two-frame event whose second frame is the garbled one, the second.
def test_the_shown_frame_is_the_event_s_worst(monkeypatch):
    import numpy as np
    clean = np.arange(192, dtype=float)
    garbled = np.random.default_rng(3).permutation(clean)
    pictures = {99: clean, 100: clean + 1.0, 101: garbled, 102: clean}
    monkeypatch.setattr(CLS, "dv_thumbnails", lambda dv, f, n: np.array([pictures[f]]))
    assert CLS.shown_frame("t.dv", 100, 2, NTSC) == 101
    assert CLS.shown_frame("t.dv", 100, 2, NTSC, keep_frame=100) == 100      # the frame that kept the event
    assert CLS.shown_frame("t.dv", 100, 1, NTSC) == 100



# Every route that blinks a finding -- the GUI and blink_align's decided,
# --repairs and --misaligned spots -- centres the blink on the frame the
# finding's still shows large, here the second frame of a two-frame event.
def test_every_blink_route_centres_on_the_shown_frame(tmp_path, monkeypatch):
    root, working, _ = blink_pair(tmp_path)
    (root / "capture").mkdir()
    row = plan_row("capture", "00:06:40.000", 11988, "recapture", verdict="DV only", frames="2",
                   shown_frame="11989")
    (root / "capture" / row["stills"]).write_bytes(b"\x89PNG fake")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    REV.write_plan(str(root))
    key = REV.item_key(row)
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("recapture",), ""))
    (pair,) = pairs_of(root)
    shown = 11989 / pair.fps
    assert REV.finding_secs(row, pair.fps) == pytest.approx(shown)
    ((region, _),) = BLK.decided_spots(str(root), pair, 60)
    assert region.dv_secs == pytest.approx(shown)
    monkeypatch.setattr(GUI.blk, "blink", fake_blink)
    monkeypatch.setattr(GUI.blk, "every_pair", lambda root: pairs_of(root))
    name = GUI.make_blink(str(root), key, {pair.tape: pair})
    assert name.endswith(BLK.hms(shown).replace(":", "-"))
    # A misaligned finding is blinked at its shown frame too.
    mis = dict(row, action="inspect", verdict="misaligned")
    REV.write_findings(str(root / "capture" / "findings.tsv"), [],
                       [{k: v for k, v in mis.items() if k not in ("tape", "sev")}])
    (root / "capture" / "verdicts.json").write_text(json.dumps({
        "alignment": str(working), "dv_fps": NTSC,
        "alignment_points_judged": json.loads(working.read_text())["offset_points"],
        "results": [{"verdict": "misaligned", "dv_secs": 400.0, "dvd_secs": 401.0}]}))
    REV.write_plan(str(root))
    ((region, _),) = BLK.misaligned_spots(str(root), pairs_of(root)[0], 60)
    assert region.dv_secs == pytest.approx(shown)


# Across a break the still's strip is laid out from the anchors -- the last
# good frame, frames sampled between, the first good frame -- and the frame
# shown large is chosen among those; the recorded frame is the same one.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_the_recorded_frame_is_the_one_an_anchored_still_shows(tmp_path, monkeypatch):
    dv, _ = blank_tape(tmp_path)
    fps = 30000 / 1001
    anchors = {"dv_last_good": 45, "dv_first_good": 60, "dvd_last_good": 45 / fps, "dvd_first_good": 60 / fps}
    frames, _ = CLS.still_frames(50, 5, fps, anchors)
    assert frames[0] == 45 and frames[-1] == 60 and frames != CLS.still_frames(50, 5, fps)[0]
    drawn = []
    real = CLS.render_tiles
    monkeypatch.setattr(CLS, "render_tiles", lambda specs: (drawn.extend(specs), real(specs)))
    CLS.write_stills(str(tmp_path / "stills"), 1, "blank", str(dv), None, 50 / fps, 0.0, fps, 0.0, 5, None,
                     ["a title"], anchors=anchors)
    (hero,) = [t for t in drawn if t.path.endswith("_hdv.png")]
    assert hero.frame == CLS.shown_frame(str(dv), 50, 5, fps, anchors) and hero.frame in frames


# --add-shown-frames records, for findings built before the column existed,
# the frame each still shows -- the anchored choice included -- writing each
# findings.tsv whole. A finding whose frames cannot be read is left blank and
# named, and the run fails: never a guessed first frame.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_shown_frames_are_added_from_the_verdicts_or_left_blank(tmp_path, monkeypatch):
    import frame_access as fa
    dv, _ = blank_tape(tmp_path)
    fps = 30000 / 1001
    anchors = {"dv_last_good": 45, "dv_first_good": 60, "dvd_last_good": 45 / fps, "dvd_first_good": 60 / fps}
    root = tmp_path / "review"
    (root / "hi8_a").mkdir(parents=True)
    (root / "hi8_a" / "verdicts.json").write_text(json.dumps({"dv": str(dv), "dv_fps": fps, "results": [
        {"index": 1, "dv_secs": 50 / fps, "frame_count": 5, "break": anchors, "scene_kept": None}]}))
    row = plan_row("hi8_a", REV.hms(50 / fps), 50, "accept", index="1", frames="5", type="blank", rows="")
    findings = root / "hi8_a" / "findings.tsv"
    REV.write_findings(str(findings), ["# findings\n"], [{k: v for k, v in row.items() if k not in ("tape", "sev")}])
    assert REV.add_shown_frames(str(root)) == (1, [], [])
    (got,) = REV.read_findings(str(findings))[1]
    assert int(got["shown_frame"]) == REV.cls.shown_frame(str(dv), 50, 5, fps, anchors)
    assert REV.read_findings(str(findings))[0] == ["# findings\n"] and not list((root / "hi8_a").glob("*.tmp"))
    REV.write_findings(str(findings), ["# findings\n"], [dict(got, shown_frame="")])

    def unreadable(*a, **k):
        raise fa.ReadFailed("ffmpeg exited with status 1")
    monkeypatch.setattr(REV.cls, "shown_frame", unreadable)           # the build's own judge module
    filled, failed, _ = REV.add_shown_frames(str(root))
    assert filled == 0 and len(failed) == 1 and "could not be read" in failed[0]
    assert REV.read_findings(str(findings))[1][0]["shown_frame"] == ""
    monkeypatch.setattr(sys, "argv", ["build_dropout_findings.py", "--root", str(root), "--add-shown-frames"])
    assert REV.main() == 1
    monkeypatch.undo()
    # A finding with no verdict at its time fails the run; a hand mark, which
    # has none by nature, is passed over.
    mark = plan_row("hi8_a", "00:00:01.000", 30, "missed", index="0", type="mark", rows="")
    stray = plan_row("hi8_a", "00:00:02.500", 75, "inspect", index="7", rows="")
    REV.write_findings(str(findings), ["# findings\n"], [{k: v for k, v in x.items() if k not in ("tape", "sev")}
                                                        for x in (dict(got, shown_frame=""), mark, stray)])
    filled, failed, _ = REV.add_shown_frames(str(root))
    assert filled == 1 and failed == ["hi8_a 00:00:02.500 (#7): no verdict at that time"]
    # A tape whose verdicts cannot be read fails the run, naming it.
    (root / "hi8_a" / "verdicts.json").write_text("{not json")
    filled, failed, _ = REV.add_shown_frames(str(root))
    assert filled == 0 and len(failed) == 1 and failed[0].startswith("hi8_a: verdicts.json not readable")



# A donor still shows the frame the finding's own still shows (hero_frame),
# not one it would choose without the break anchors or the frame that kept
# the event; and a verdict reused from the last run keeps the frame it
# recorded rather than reading the capture again.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV")
def test_a_donor_still_shows_the_finding_s_frame(tmp_path, monkeypatch):
    dv, _ = blank_tape(tmp_path)
    fps = 30000 / 1001
    drawn = []
    real = CLS.render_tiles
    monkeypatch.setattr(CLS, "render_tiles", lambda specs: (drawn.extend(specs), real(specs)))
    CLS.write_stills(str(tmp_path / "stills"), 1, "blank_donor", str(dv), None, 50 / fps, 0.0, fps, 0.0, 5, None,
                     ["a title"], other="DONOR", hero_frame=53)
    (hero,) = [t for t in drawn if t.path.endswith("_hdv.png")]
    assert hero.frame == 53
    assert "shown_frame" in CLS.JUDGED_FIELDS


# A still's DVD row moves from the drift model's moment only where a DV frame
# of the strip pins the move: the same picture on the DVD (0.98 or better)
# and clearly so against the DVD frames either side. Frames that pin nothing
# decide nothing.
def test_a_still_s_dvd_row_moves_only_where_a_frame_pins_it(monkeypatch):
    import numpy as np
    mod = CLS
    rng = np.random.default_rng(5)
    fps = 30000 / 1001
    monkeypatch.setattr(mod, "BREAK_FLAT", 0.0)

    def place(dv, dvd, ev, n):
        monkeypatch.setattr(mod, "dv_thumbnails", lambda path, f, k, size=None: np.array([dv[f]]))
        monkeypatch.setattr(mod, "dvd_thumbnails", lambda path, start, count, dvd_start, fps, size=None:
                            np.array([dvd[round(start * fps) + k] for k in range(count)]))
        frames, _ = CLS.still_frames(ev, n, fps)
        return mod.place_dvd_row("dv", "dvd", frames, ev, n, ev / fps, 0.0, fps)

    def moving(count):                          # each frame its own picture, as in a pan
        return [rng.random(48) for _ in range(count)]

    def transfer(pictures, noise=0.02):          # another transfer: never pixel for pixel
        return [p + rng.normal(0, noise, 48) for p in pictures]

    # A still shot cut to a moving one: the still frames prove nothing, and
    # the DVD frame a frame early that happens to match the first one best
    # cannot move the row; the moving frames pin the model's moment.
    still = rng.random(48)
    dv = [still + rng.normal(0, 0.01, 48) if f < 105 else p for f, p in enumerate(moving(120))]
    dvd = transfer(dv)
    dvd[100] = dv[101].copy()
    assert place(dv, dvd, 103, 2) == 0
    # A slow pan, with the DVD's own damage from the event on: garbled frames
    # that match no DV frame. Averaged over the strip they would drag the row
    # three frames early, onto clean frames from another moment; the clean
    # frames before the event pin the model's moment.
    sig = np.convolve(rng.normal(0, 1, 400), np.ones(9) / 9, mode="same")
    dv = [sig[f:f + 48] * 40 + 100 for f in range(120)]
    dvd = [p + rng.normal(0, 0.5, 48) for p in dv]
    for f in range(103, 109):
        dvd[f] = rng.random(48) * 100            # garbage on the DVD

    def strip_mean(shift):
        return np.mean([CLS.corr_rows(np.array([dvd[f + shift]]), dv[f])[0] for f in (101, 102, 104, 105)])
    assert strip_mean(-3) > strip_mean(0)       # what an average would have chosen
    assert place(dv, dvd, 103, 1) == 0
    # The model two frames off, in a moving scene: the frames pin the move.
    dv = moving(120)
    dvd = transfer([dv[f - 2] if f >= 2 else dv[0] for f in range(120)])
    assert place(dv, dvd, 103, 1) == 2
    # A still scene: nothing pins anything, and the model stands.
    dv = [still + rng.normal(0, 0.005, 48) for _ in range(120)]
    assert place(dv, transfer(dv, 0.005), 103, 1) == 0

    # One informative DV frame each below (the rest flat, and passed over),
    # so what the row does is that frame's proof alone.
    monkeypatch.setattr(mod, "BREAK_FLAT", 1e-6)
    flat = np.full(48, 50.0)

    def lone(at, picture_at, ev=50, garbage_at_model=True, exact=False):
        pictures = moving(120)
        dv = [flat.copy() for _ in range(120)]
        dvd = [rng.random(48) * 100 for _ in range(120)]
        for f, where in zip(at, picture_at):
            dv[f] = pictures[f]
            if garbage_at_model:
                dvd[f] = rng.random(48) * 100
            for w in where:
                dvd[w] = pictures[f].copy() if exact else pictures[f] + rng.normal(0, 0.02, 48)
        return place(dv, dvd, ev, 1)

    # The control: one frame proves a move of one.
    assert lone([48], [[49]]) == 1
    # The same picture at the model's moment and three frames early, exactly
    # or near enough: it proves neither, and the model stands.
    assert lone([48], [[48, 45]], garbage_at_model=False) == 0
    assert lone([48], [[48, 45]], garbage_at_model=False, exact=True) == 0
    # A match at the edge of the six-frame search has only one neighbour in
    # it: it proves nothing.
    assert lone([48], [[42]]) == 0
    # Near the start of the file the search begins at 0, but it still reaches
    # only six frames either side of the model: a picture nine frames on is
    # outside it.
    assert lone([0], [[9]], ev=2) == 0
    # Two frames proving different moves: the model stands; the same move:
    # the row moves.
    assert lone([48, 52], [[49], [51]]) == 0
    assert lone([48, 52], [[49], [53]]) == 1


# A DVD transfer often stops before the capture does. An event past its
# last frame has nothing to be compared with: it is "not compared" -- as on a
# tape with no DVD, a recapture offered with its outcome unknown -- not "DV
# only" from the frames nearest the DVD's end, and adds no break anchor. Its
# still shows the DV frames beside tiles saying there is no DVD frame.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make DV and an MPEG")
def test_an_event_past_the_end_of_the_dvd_is_not_compared(tmp_path):
    import subprocess
    dv, dvd = blank_tape(tmp_path)
    short = tmp_path / "short.mpg"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv411p",
                    "-s", "720x480", "-r", "30000/1001", "-i", str(tmp_path / "bad.yuv"), "-frames:v", "40",
                    "-c:v", "mpeg2video", "-q:v", "2", "-an", "-f", "mpeg", str(short)], check=True)
    (tmp_path / "align.json").write_text(json.dumps({"left_file": str(short), "right_file": str(dv), "offset": 0.0}))
    out = subprocess.run([sys.executable, str(HERE / "judge_dropouts.py"), "--events", str(tmp_path / "events.json"),
                          "--alignment", str(tmp_path / "align.json"), "--json", str(tmp_path / "v.json"),
                          "--stills", str(tmp_path / "stills"), "--worklist", str(tmp_path / "w.tsv")],
                         capture_output=True, text=True)
    assert out.returncode == 0, out.stdout[-1500:] + out.stderr[-1500:]
    v = json.loads((tmp_path / "v.json").read_text())
    (r,) = v["results"]
    assert (r["verdict"], r["break"], r["match"]) == ("not compared", None, None)
    assert "outside the DVD transfer" in r["dvd"]
    assert r["measured"] is False and v["recorded_breaks"] == []           # nothing measured: settled again next run
    (row,) = REV.read_findings(str(tmp_path / "w.tsv"))[1]
    assert row["action"] == "recapture"
    assert r["stills"] and all((tmp_path / p).exists() for p in r["stills"])
    lo, hi = CLS.dvd_coverage(str(short), CLS.probe_start_time(str(short)))
    assert lo == pytest.approx(0.0, abs=0.05) and hi == pytest.approx(39 / (30000 / 1001), abs=0.05)
    assert CLS.outside_dvd(50 / 29.97, 55 / 29.97, (lo, hi), 30000 / 1001)
    assert not CLS.outside_dvd(10 / 29.97, 15 / 29.97, (lo, hi), 30000 / 1001)


# A transfer's audio can run on past its last picture: the container's
# duration is then the audio's, and the last picture is found further back.
@pytest.mark.skipif(not __import__("shutil").which("ffmpeg"), reason="ffmpeg is needed to make an MPEG")
def test_the_dvd_s_last_picture_is_found_when_its_audio_runs_on(tmp_path):
    import subprocess
    mpg = tmp_path / "longer_audio.mpg"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y",
                    "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30000/1001:duration=0.87",
                    "-f", "lavfi", "-i", "sine=frequency=440:duration=8",
                    "-c:v", "mpeg2video", "-c:a", "mp2", "-f", "mpeg", str(mpg)], check=True)
    lo, hi = CLS.dvd_coverage(str(mpg), CLS.probe_start_time(str(mpg)))
    assert hi - lo == pytest.approx(25 / (30000 / 1001), abs=0.05)          # 26 pictures: the last starts at 25


# Coverage and the break anchors are settled together: an event is judged
# against the DVD exactly when its moment, mapped by the model the anchors
# make, is inside the transfer. Here a stand-in anchor step moves the model
# half a second whenever event "B"'s break is in, and the DVD runs to 1.301 s.
def test_coverage_and_break_anchors_settle_together(monkeypatch):
    mod = CLS
    fps = 30000 / 1001
    cover = (0.0, 1.301)

    def ev(t, whole=True):
        return {"type": "blank" if whole else "line", "rows": None if whole else [10, 11],
                "start_secs": t, "end_secs": t + 1 / fps}

    def anchors_move(by):
        def step(base, sign, results, fps, declined=()):
            moved = any(r["break"] == "B" for r in results)
            return ({"offset": base.get("offset", 0.0) + (by if moved else 0.0)}, ["pt"] if moved else [])
        monkeypatch.setattr(mod, "alignment_with_anchors", step)

    asked = {}

    def analyse(i, e, off):
        asked[i] = off
        return (None, None, "B" if i == 2 else "other")

    def mapped(model, e):
        return e["start_secs"] + mod.offset_for_dv(model, 1, e["start_secs"])

    # Covered at first, pushed past the end by B's anchor: outside, and its
    # mapped moment on the settled model is past the end too.
    anchors_move(+0.5)
    events = [ev(1.20, whole=False), ev(0.50)]
    model, points, breaks, outside = mod.settle_coverage(events, {"offset": 0.0}, 1, cover, fps, [], analyse)
    assert outside == {1} and mapped(model, events[0]) > cover[1] and 2 in breaks
    # Outside at first, pulled inside: judged, and a whole-frame event newly
    # covered is analysed on the model that covers it.
    anchors_move(-0.5)
    asked.clear()
    events = [ev(1.20, whole=False), ev(0.20), ev(1.10)]
    model, points, breaks, outside = mod.settle_coverage(events, {"offset": 0.5}, 1, cover, fps, [], analyse)
    assert outside == set() and mapped(model, events[0]) <= cover[1]
    assert asked[3] == pytest.approx(0.0) and 3 in breaks
    # An event whose own anchor moves it out, and back in once taken away:
    # no answer holds, and that is said rather than guessed.
    anchors_move(+0.5)
    with pytest.raises(ValueError, match="#2"):
        mod.settle_coverage([ev(0.20), ev(1.00)], {"offset": 0.0}, 1, cover, fps, [], analyse)


# A chain settles however long it is: each event newly covered adds an
# anchor that moves the next one inside, twelve times over.
def test_a_long_chain_of_coverage_settles(monkeypatch):
    mod = CLS
    fps = 30000 / 1001
    cover = (0.0, 1.0)
    events = [{"type": "blank", "rows": None, "start_secs": t, "end_secs": t + 1 / fps}
              for t in [0.5] + [1.0 + k / fps for k in range(1, 13)]]
    monkeypatch.setattr(mod, "alignment_with_anchors", lambda base, sign, results, fps, declined=():
                        ({"offset": -len(results) / fps}, [None] * len(results)))
    model, points, breaks, outside = mod.settle_coverage(events, {"offset": 0.0}, 1, cover, fps, [],
                                                         lambda i, e, off: (None, None, "anchor"))
    assert outside == set() and len(breaks) == 13 and len(points) == 13


# A decision keeps the proposal it was made on. When a rebuild changes what
# the finding proposes, the review page flags it -- the "proposal changed
# since decided" list, and a line saying what it proposed then -- until it is
# decided again on what it proposes now.
def test_a_proposal_changed_since_deciding_is_flagged_until_decided_again(tmp_path):
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    GUI.save(str(root), key, ["recapture"], "")
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert (e["proposed"], e["verdict"]) == ("recapture", "DV only")
    assert REV.proposal_changes(str(root), REV.plan_rows(str(root))) == {}
    # A rebuild finds the DVD has it too: it now proposes a repair.
    REV.record_plan_decisions(str(root))
    findings = root / "hi8_a" / "findings.tsv"
    head, rows = REV.read_findings(str(findings))
    for r in rows:
        if r["dv_time"] == "00:10:00.000":
            r["action"], r["verdict"] = "repair", "on DVD"
    REV.write_findings(str(findings), head, rows)
    REV.write_plan(str(root))
    (item,) = [i for i in GUI.items(str(root)) if i["key"] == key]
    assert item["changed"] and item["marks"] == ["recapture"]
    assert any(d.startswith("decided when it proposed RECAPTURE (DV only); it now proposes REPAIR")
               for d in item["details"])
    # Decided again -- the same box -- on what it proposes now: no longer flagged.
    GUI.save(str(root), key, ["recapture"], "the DVD frame is a frame late")
    (item,) = [i for i in GUI.items(str(root)) if i["key"] == key]
    assert not item["changed"]
    page = GUI.PAGE
    assert '<option value="changed">proposal changed since decided</option>' in page
    assert 'class="actions"' in page and ".actions { position:sticky" in page


# The decisions a record holds give the ledger's entries the proposal they
# were decided on, before the plans' own decisions are recorded with today's.
def test_restore_gives_ledger_decisions_their_proposal_from_the_record(tmp_path):
    spec = importlib.util.spec_from_file_location("decision_record", HERE / "decision_record.py")
    DR = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(DR)
    root = gui_tree(tmp_path)
    key = "a  00:10:00.000  line rows 10-12 (1 frame(s))"
    (row,) = [r for r in REV.plan_rows(str(root)) if REV.item_key(r) == key]
    record = tmp_path / "record.tsv"
    DR.write_record(str(record), str(tmp_path / "elsewhere"),
                    [dict(DR.record_row(str(root), key, row, "recapture", "", "plan"), proposed="inspect",
                          verdict="inconclusive")])
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("recapture",), ""))
    # Recorded before proposals were kept, then filled in with today's when
    # the plans were written: the record's proposal is the one it was made on.
    for today in ("", "recapture"):
        entry = REV.ledger_entry(key, row, "recapture", "", "plan")
        entry["proposed"] = today
        entry["verdict"] = "DV only" if today else ""
        REV.write_review_ledger(str(root), [entry])
        assert DR.main(["restore", "--record", str(record), "--root", str(root)]) == 0
        (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
        assert (e["proposed"], e["verdict"]) == ("inspect", "inconclusive"), today
        assert key in REV.proposal_changes(str(root), REV.plan_rows(str(root)))  # inspect then, recapture now
    # A decision changed since the record keeps the proposal it was changed on.
    entry = REV.ledger_entry(key, row, "repair", "", "plan")
    REV.write_review_ledger(str(root), [entry])
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("repair",), ""))
    assert DR.main(["restore", "--record", str(record), "--root", str(root)]) == 0
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert e["proposed"] == "recapture"
    assert REV.set_decision(str(root / "REVIEW_PLAN.md"), key, REV.Decision(("recapture",), ""))
    REV.write_review_ledger(str(root), [dict(REV.ledger_entry(key, row, "recapture", "", "plan"), proposed="")])
    assert DR.main(["restore", "--record", str(record), "--root", str(root)]) == 0
    # Kept on the review page after that: decided on what it proposes now,
    # and a later restore leaves it so.
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert e["proposed"] == "inspect"
    GUI.save(str(root), key, ["recapture"], "")
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert (e["proposed"], e["source"]) == ("recapture", "page")
    assert DR.main(["restore", "--record", str(record), "--root", str(root)]) == 0
    (e,) = [x for x in REV.read_review_ledger(str(root)) if x["key"] == key]
    assert (e["proposed"], e["source"]) == ("recapture", "page")
    assert key not in REV.proposal_changes(str(root), REV.plan_rows(str(root)))


# On the review page, a finding whose proposal changed since it was decided
# can be kept as decided without unticking anything: "keep decision" (or c)
# submits its boxes and note as they stand. The panel drops the warning at
# once; the finding stays where it is in the list until the list is chosen
# again.
KEEP_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const els = {}, posted = [], keys = [];
let boxes = [];
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() {},
    set innerHTML(h) { this._h = h; if (id === 'boxes') boxes = [...h.matchAll(/data-box="([^"]+)"( checked)?/g)]
      .map(m => ({dataset: {box: m[1]}, checked: !!m[2]})); },
    get innerHTML() { return this._h || ''; }});
}
global.document = {getElementById: el, activeElement: null,
  addEventListener(type, f) { if (type === 'keydown') keys.push(f); },
  querySelectorAll: sel => sel === '#boxes input:checked' ? boxes.filter(b => b.checked)
    : sel === '#zoom button' ? [] : boxes};
global.window = {addEventListener() {}};
global.localStorage = {getItem: () => null, setItem() {}};
global.Image = function () {};
const warn = 'decided when it proposed INSPECT (inconclusive); it now proposes RECAPTURE -- decide it again';
const item = (key, time, changed) => ({key, short: 'a', time, action: 'recapture', label: 'RECAPTURE', what: 'w',
  details: changed ? ['verdict: DV only', warn] : ['verdict: DV only'], changed,
  boxes: ['recapture', 'repair', 'ignore', 'undecided', 'misaligned'], marks: ['recapture'], note: 'kept', stills: []});
const items = [item('k1', '00:01', true), item('k2', '00:02', true), item('k3', '00:03', false)];
global.fetch = (url, opts) => {
  if (url === '/api/items') return Promise.resolve({json: () => Promise.resolve(items), ok: true});
  posted.push(JSON.parse(opts.body));
  return Promise.resolve({ok: true, json: () => Promise.resolve({saved: 'x'})});
};
el('filter').value = 'changed';
eval(script);
const wait = () => new Promise(r => setTimeout(r, 20));
setTimeout(async () => {
  const before = {title: els.title.textContent, pos: els.pos.textContent, keep: els.keep.hidden};
  await els.keep.onclick(); await wait();
  const after = {details: els.details.innerHTML, keep: els.keep.hidden, pos: els.pos.textContent};
  await els.next.onclick(); await wait();
  const moved = {title: els.title.textContent, pos: els.pos.textContent};
  for (const f of keys) f({key: 'c', target: {tagName: 'BODY'}, preventDefault() {}}); await wait();
  await els.first.onclick(); await wait();
  console.log(JSON.stringify({before, after, moved, posted, end: els.pos.textContent}));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_page_keeps_a_decision_whose_proposal_changed(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(KEEP_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["before"] == {"title": "a  00:01", "pos": "1 / 2", "keep": False}     # the two flagged, not k3
    assert out["posted"][0] == {"key": "k1", "marks": ["recapture"], "note": "kept"}  # as it stood
    assert "decided when it proposed" not in out["after"]["details"] and out["after"]["keep"] is True
    assert out["moved"] == {"title": "a  00:02", "pos": "2 / 2"}                    # the list holds still
    assert out["posted"][1] == {"key": "k2", "marks": ["recapture"], "note": "kept"}  # kept with c
    assert out["end"] == "1 / 2"



# A list keeps its focus through a choice and through up and down, which
# choose one option after another; a key of the page's leaves it, and does
# not move it as well; a key with Ctrl, Alt or Cmd is the browser's, never a
# verdict or a box.
LIST_FOCUS_HARNESS = KEEP_HARNESS.replace(
    "focus() {}, blur() {},", "focus() {}, blur() { this.blurred = true; },").replace(
    """  const before = {title: els.title.textContent, pos: els.pos.textContent, keep: els.keep.hidden};
  await els.keep.onclick(); await wait();
  const after = {details: els.details.innerHTML, keep: els.keep.hidden, pos: els.pos.textContent};
  await els.next.onclick(); await wait();
  const moved = {title: els.title.textContent, pos: els.pos.textContent};
  for (const f of keys) f({key: 'c', target: {tagName: 'BODY'}, preventDefault() {}}); await wait();
  await els.first.onclick(); await wait();
  console.log(JSON.stringify({before, after, moved, posted, end: els.pos.textContent}));""",
"""  const list = {tagName: 'SELECT', blur() { this.blurred = true; }};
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
  console.log(JSON.stringify({choosing, shortcuts, left, moved: [start, els.pos.textContent]}));""")


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_arrows_move_the_findings_after_a_list_is_chosen(tmp_path):
    import re, subprocess
    assert LIST_FOCUS_HARNESS.count("this.blurred = true") == 2 and "const list" in LIST_FOCUS_HARNESS
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(LIST_FOCUS_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out == {"choosing": [False, False, False, False],
                   "shortcuts": {"prevented": False, "blurred": False, "saved": 0}, "left": [True, True],
                   "moved": ["1 / 3", "2 / 3"]}


# A save the server refuses leaves the finding as the plan holds it: moving
# on does not drop a finding from "not yet decided" on a decision that was
# never written.
FAILED_SAVE_HARNESS = KEEP_HARNESS.replace(
    "const items = [item('k1', '00:01', true), item('k2', '00:02', true), item('k3', '00:03', false)];",
    "const items = [Object.assign(item('k1', '00:01', false), {marks: [], note: ''}), "
    "Object.assign(item('k2', '00:02', false), {marks: [], note: ''})];").replace(
    "  posted.push(JSON.parse(opts.body));\n  return Promise.resolve({ok: true, json: () => Promise.resolve({saved: 'x'})});",
    "  posted.push(JSON.parse(opts.body));\n  return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});").replace(
    "el('filter').value = 'changed';", "el('filter').value = 'open';").replace(
    """  const before = {title: els.title.textContent, pos: els.pos.textContent, keep: els.keep.hidden};
  await els.keep.onclick(); await wait();
  const after = {details: els.details.innerHTML, keep: els.keep.hidden, pos: els.pos.textContent};
  await els.next.onclick(); await wait();
  const moved = {title: els.title.textContent, pos: els.pos.textContent};
  for (const f of keys) f({key: 'c', target: {tagName: 'BODY'}, preventDefault() {}}); await wait();
  await els.first.onclick(); await wait();
  console.log(JSON.stringify({before, after, moved, posted, end: els.pos.textContent}));""",
    """  await els.next.onclick(); await wait();
  const moved = {title: els.title.textContent, pos: els.pos.textContent};
  await els.filter.onchange(); await wait();
  console.log(JSON.stringify({posted, moved, title: els.title.textContent, pos: els.pos.textContent,
                              status: els.status.textContent}));""")


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_a_failed_save_does_not_drop_a_finding_from_the_open_list(tmp_path):
    import re, subprocess
    assert "ok: false" in FAILED_SAVE_HARNESS and "'open'" in FAILED_SAVE_HARNESS   # the harness was rewritten
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(FAILED_SAVE_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["posted"] and out["posted"][0]["key"] == "k1"           # stepping past tried to save ignore
    assert out["moved"] == {"title": "a  00:02", "pos": "2 / 2"}
    assert out["pos"] == "1 / 2" and out["title"] == "a  00:01"        # chosen again: k1 still open, unsaved


# Two edits queued before both their saves are refused: the finding goes back
# to what the server last confirmed -- in the page's model and in the boxes
# on screen -- not to the first of the two unsaved edits, and moving on
# leaves it in "not yet decided".
TWO_REFUSED_HARNESS = FAILED_SAVE_HARNESS.replace(
    """  await els.next.onclick(); await wait();
  const moved""",
    """  const box = name => boxes.find(b => b.dataset.box === name);
  box('recapture').checked = true; els.boxes.onchange({target: box('recapture')});
  box('repair').checked = true; els.boxes.onchange({target: box('repair')});
  await wait(); await wait();
  const checked = boxes.filter(b => b.checked).map(b => b.dataset.box);
  await els.next.onclick(); await wait();
  const moved""").replace("JSON.stringify({posted, moved,", "JSON.stringify({posted, checked, moved,")


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_two_refused_saves_go_back_to_what_was_confirmed(tmp_path):
    import re, subprocess
    assert "box('repair')" in TWO_REFUSED_HARNESS                       # the harness was rewritten
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(TWO_REFUSED_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert [p["marks"] for p in out["posted"][:2]] == [["recapture"], ["recapture", "repair"]]   # both refused
    assert out["checked"] == ["ignore"]                     # the boxes as the plan holds it: nothing decided
    assert out["moved"] == {"title": "a  00:02", "pos": "2 / 2"}
    assert out["pos"] == "1 / 2" and out["title"] == "a  00:01"   # chosen again: still in "not yet decided"


# Working through "not yet decided", the list holds still: the position
# counts up to a fixed total and "previous" goes back to a finding just
# decided. Chosen again, the list is what its name says.
COUNT_HARNESS = KEEP_HARNESS.replace(
    "const items = [item('k1', '00:01', true), item('k2', '00:02', true), item('k3', '00:03', false)];",
    "const items = ['k1', 'k2', 'k3', 'k4'].map((k, n) => Object.assign(item(k, `00:0${n + 1}`, false), "
    "{marks: [], note: ''}));").replace("el('filter').value = 'changed';", "el('filter').value = 'open';")
COUNT_HARNESS = COUNT_HARNESS[:COUNT_HARNESS.index("setTimeout(async () => {")] + """setTimeout(async () => {
  const where = () => `${els.pos.textContent} ${els.title.textContent}`;
  const out = {start: where()};
  await els.next.onclick(); await wait(); out.second = where();
  await els.next.onclick(); await wait(); out.third = where();
  await els.prev.onclick(); await wait(); out.back = where();
  await els.filter.onchange(); await wait(); out.again = where();
  out.posted = posted.map(p => [p.key, p.marks]);
  console.log(JSON.stringify(out));
}, 20);
"""

# Reloaded, the page comes back to the finding it was last on -- or, where
# that one has been decided and has left "not yet decided", to the next one
# the list holds.
RESUME_HARNESS = KEEP_HARNESS.replace(
    "const items = [item('k1', '00:01', true), item('k2', '00:02', true), item('k3', '00:03', false)];",
    "const items = ['k1', 'k2', 'k3', 'k4'].map((k, n) => Object.assign(item(k, `00:0${n + 1}`, false), "
    "{marks: n < 2 ? ['ignore'] : [], note: ''}));").replace(
    "global.localStorage = {getItem: () => null, setItem() {}};",
    "global.localStorage = {getItem: k => k === 'dropout-review' ? "
    "JSON.stringify({tape: '', filter: 'open', key: process.argv[3]}) : null, setItem() {}};")
RESUME_HARNESS = RESUME_HARNESS[:RESUME_HARNESS.index("setTimeout(async () => {")] + """setTimeout(() => {
  console.log(JSON.stringify(`${els.pos.textContent} ${els.title.textContent}`));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_list_holds_still_while_it_is_worked_through(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(COUNT_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert (out["start"], out["second"], out["third"]) == ("1 / 4 a  00:01", "2 / 4 a  00:02", "3 / 4 a  00:03")
    assert out["back"] == "2 / 4 a  00:02"                   # decided, and still there to go back to
    # Stepping past a finding either way decides it, as it always has.
    assert out["posted"] == [["k1", ["ignore"]], ["k2", ["ignore"]], ["k3", ["ignore"]]]
    assert out["again"] == "1 / 1 a  00:04"                  # chosen again: only what is still open
    (tmp_path / "harness.js").write_text(RESUME_HARNESS)
    for key, expect in (("k3", "1 / 2 a  00:03"), ("k2", "1 / 2 a  00:03"), ("k4", "2 / 2 a  00:04")):
        r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js"), key],
                           capture_output=True, text=True, timeout=30)
        assert r.returncode == 0, r.stderr
        assert json.loads(r.stdout.strip().splitlines()[-1]) == expect, key


# "To act on" lists what still needs doing: the findings decided splice,
# recapture or repair, and the undecided ones proposing an action -- never one
# decided ignore, so once everything is decided it is the work left.
ACT_HARNESS = KEEP_HARNESS.replace(
    "const items = [item('k1', '00:01', true), item('k2', '00:02', true), item('k3', '00:03', false)];",
    "const items = [['k1', 'recapture', ['ignore']], ['k2', 'recapture', ['recapture']], ['k3', 'recapture', []], "
    "['k4', 'minor', []], ['k5', 'minor', ['repair']], ['k6', 'repair', ['ignore', 'misaligned']], "
    "['k7', 'accept', ['splice', 'repair']]].map(([k, action, marks], n) => "
    "Object.assign(item(k, `00:0${n + 1}`, false), {action, marks}));").replace(
    "el('filter').value = 'changed';", "el('filter').value = 'act';")
ACT_HARNESS = ACT_HARNESS[:ACT_HARNESS.index("setTimeout(async () => {")] + """setTimeout(async () => {
  const titles = [];
  const total = parseInt(els.pos.textContent.split('/')[1], 10);
  for (let n = 1; n <= total; n++) {
    els.pos.onclick(); els.goto.value = String(n); els.goto.onkeydown({key: 'Enter', preventDefault() {}}); await wait();
    titles.push(els.title.textContent);
  }
  console.log(JSON.stringify({titles, posted}));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_to_act_on_leaves_out_what_was_decided_ignore(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(ACT_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    # k2 decided recapture, k3 undecided proposing one, k5 and k7 decided an
    # action on a proposal of none; not k1 or k6 (ignore), nor k4 (minor, undecided).
    assert out["titles"] == ["a  00:02", "a  00:03", "a  00:05", "a  00:07"]
    assert out["posted"] == []                                    # jumping decides nothing
    assert '<option value="act">to act on: splice, recapture, repair</option>' in GUI.PAGE


# A donor still marks the damaged rows as the finding's own still does: for a
# band the rows are the finding's (worked out from its band), which the
# verdict does not hold.
def test_a_donor_still_marks_the_finding_s_damaged_rows():
    assert REV.damaged_rows({"rows": "437-459", "type": "band"}, {"rows": None}) == (437, 459)
    assert REV.damaged_rows({"rows": "120-121", "type": "line"}, {"rows": [120, 121]}) == (120, 121)
    assert REV.damaged_rows({"rows": "", "type": "blank"}, {"rows": None}) is None
    assert REV.damaged_rows({"type": "line"}, {"rows": [10, 12]}) == (10, 12)


# A blink saved and installed has its frames and page tidied away. Reloading
# it, or coming back to it, goes to the finding it was made for -- rather
# than failing on every request and leaving the page unusable.
def test_a_tidied_blink_sends_the_browser_back_to_its_finding(tmp_path):
    import http.client, threading, urllib.parse
    root, working, key, pairs = gui_blink_tree(tmp_path)
    server = GUI.serve(str(root), pairs=pairs)
    name = "capture_repair_00-06-40.000"
    server.RequestHandlerClass.blinks[name] = key
    os.makedirs(root / "blinks" / "gui" / name)                         # only its saved offset is left
    (root / "blinks" / "gui" / name / "saved_offset_x.json").write_text("{}")
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=10)
        conn.request("GET", f"/blink/{name}/")
        r = conn.getresponse()
        assert r.status == 303
        where = r.getheader("Location")
        assert where.startswith("/#") and json.loads(urllib.parse.unquote(where[2:])) == {"key": key}
    finally:
        server.shutdown()
        server.server_close()


# End jumps to the last finding of the list, as Home does to the first:
# a jump, which decides nothing on the way.
END_HARNESS = KEEP_HARNESS.replace("el('filter').value = 'changed';", "el('filter').value = 'all';")
END_HARNESS = END_HARNESS[:END_HARNESS.index("setTimeout(async () => {")] + """setTimeout(async () => {
  for (const f of keys) f({key: 'End', target: {tagName: 'BODY'}, preventDefault() {}}); await wait();
  console.log(JSON.stringify({pos: els.pos.textContent, title: els.title.textContent, posted}));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_end_jumps_to_the_last_finding_deciding_nothing(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(END_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert (out["pos"], out["title"], out["posted"]) == ("3 / 3", "a  00:03", [])


# The position is also the way to jump: click it (or g), type a number,
# Enter goes there -- 1 the first, the count the last, anything between --
# and Esc goes nowhere. End goes to the last. A jump decides nothing.
GOTO_HARNESS = KEEP_HARNESS.replace("el('filter').value = 'changed';", "el('filter').value = 'all';")
GOTO_HARNESS = GOTO_HARNESS[:GOTO_HARNESS.index("setTimeout(async () => {")] + """setTimeout(async () => {
  const where = () => els.pos.textContent;
  const out = {};
  els.pos.onclick(); out.field = !els.goto.hidden && els.goto.value === '1' && els.goto.max === '3';
  els.goto.value = '3'; els.goto.onkeydown({key: 'Enter', preventDefault() {}}); await wait(); out.third = where();
  for (const f of keys) f({key: 'g', target: {tagName: 'BODY'}, preventDefault() {}});
  els.goto.value = '2'; els.goto.onkeydown({key: 'Enter', preventDefault() {}}); await wait(); out.second = where();
  els.pos.onclick(); els.goto.value = '1'; els.goto.onkeydown({key: 'Escape', preventDefault() {}}); await wait();
  out.escaped = where(); out.closed = els.goto.hidden && !els.pos.hidden;
  for (const f of keys) f({key: 'End', target: {tagName: 'BODY'}, preventDefault() {}}); await wait(); out.end = where();
  out.posted = posted;
  console.log(JSON.stringify(out));
}, 20);
"""


@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_position_takes_a_number_to_go_to(tmp_path):
    import re, subprocess
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(GOTO_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["field"] is True
    assert (out["third"], out["second"], out["escaped"], out["end"]) == ("3 / 3", "2 / 3", "2 / 3", "3 / 3")
    assert out["closed"] is True and out["posted"] == []



# The decision page's "finished: stop the page" button: the server answers,
# then stops -- serve_forever returns, as Ctrl-C in the terminal would make it.
def test_the_decision_page_can_be_stopped_from_the_page(tmp_path):
    import threading
    import urllib.request
    server = GUI.serve(str(tmp_path), 0, "", pairs={})
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{server.server_address[1]}/api/stop", b"{}",
                                     {"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=5) as response:
            assert json.load(response) == {"stopped": True}
        thread.join(timeout=10)
        assert not thread.is_alive()
    finally:
        server.shutdown() if thread.is_alive() else None
        server.server_close()
        thread.join()


# The last finding has a button; "finished: stop the page" saves the note
# being typed first -- with the boxes shown, as moving on would -- then stops
# the page.
@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_decision_page_has_buttons_for_the_last_finding_and_stopping(tmp_path):
    import re, subprocess
    actions = r"""
setTimeout(async () => {
  await els.last.onclick(); const last = els.title.textContent;
  await els.first.onclick(); const first = els.title.textContent;
  els.note.value = 'typed before stopping'; els.note.oninput();
  await els.stop.onclick(); await new Promise(r => setTimeout(r, 80));
  console.log(JSON.stringify({last, first, posted, status: els.status.textContent}));
}, 20);
"""
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert "00:02" in out["last"] and "00:01" in out["first"]
    assert out["posted"] == [{"key": "k1", "marks": ["ignore"], "note": "typed before stopping"}, {}]
    assert out["status"].startswith("stopped: close this tab")



# The decision page stops only once every decision is saved: a note the
# server refuses keeps the page open and stays in its box, and the next
# click on "finished: stop the page" sends it again before stopping.
@pytest.mark.skipif(not __import__("shutil").which("node"), reason="node runs the page's script")
def test_the_decision_page_stops_only_once_every_decision_is_saved(tmp_path):
    import re, subprocess
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refuse = true;
global.fetch = (url, opts) => {
  if (url === '/api/decide' && refuse) {
    order.push('decide refused');
    return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  if (url !== '/api/items') order.push(url.slice(5));
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  els.note.value = 'typed, refused'; els.note.oninput();
  await els.stop.onclick();
  const refused = [order.splice(0), els.note.value, els.status.textContent];
  refuse = false;
  await els.stop.onclick(); await new Promise(r => setTimeout(r, 80));
  console.log(JSON.stringify({refused, retried: [order.splice(0), els.status.textContent], posted}));
}, 20);
"""
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", GUI.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["refused"][0] == ["decide refused"]                          # no stop asked for
    assert out["refused"][1] == "typed, refused" and out["refused"][2].startswith("not stopped: 1 decision(s)")
    assert out["retried"][0] == ["decide", "stop"] and out["retried"][1].startswith("stopped: close this tab")
    assert out["posted"] == [{"key": "k1", "marks": ["ignore"], "note": "typed, refused"}, {}]
