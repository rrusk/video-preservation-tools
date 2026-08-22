"""Tests for preview_repairs.py: the field fill, which findings are previewed,
and the build, page and report round trip."""
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("preview_repairs", HERE / "preview_repairs.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)


@pytest.mark.parametrize("failure", [RuntimeError("decoder stopped"),
                                    subprocess.CalledProcessError(1, ["ffmpeg"]), IndexError("no frame")])
def test_explore_decode_failure_returns_json_and_saves_no_mark(tmp_path, monkeypatch, failure):
    import numpy as np
    pytest.importorskip("PIL")
    item = {"key": "finding", "tape": "tape", "dv": "server-owned.dv", "shown": 1, "time": "00:00:00.033"}
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [item])
    monkeypatch.setattr(P.cu, "frame_count", lambda dv: 3)
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")

    def decode(*args):
        raise failure

    monkeypatch.setattr(P.cu, "rgb_frames", decode)
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    url = base + "/api/context?" + urllib.parse.urlencode({"key": item["key"], "frame": 1})
    mark = urllib.request.Request(base + "/api/rows", json.dumps({
        "key": item["key"], "context": True, "capture": "capture-id", "frame": 1,
        "rows": [10, 20]}).encode(), {"Content-Type": "application/json"})
    try:
        for request in (url, mark):
            with pytest.raises(urllib.error.HTTPError) as caught:
                urllib.request.urlopen(request, timeout=5)
            with caught.value as response:
                assert response.code == 400
                assert response.headers.get_content_type() == "application/json"
                assert json.load(response) == {"error": "frame 1 cannot be decoded; no mark was saved"}
        assert P.read_hand_rows(str(tmp_path)) == {}
        # A decode failure leaves the server able to serve the next frame.
        monkeypatch.setattr(P.cu, "rgb_frames", lambda *args: [np.zeros((P.cu.H, P.cu.W, 3), np.uint8)])
        with urllib.request.urlopen(url, timeout=5) as response:
            assert json.load(response)["frame"] == 1
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# The fill rebuilds each line of the damaged field on the event's rows from
# the lines above and below it -- the other field's -- and touches nothing
# else; at the picture's edge the one neighbour there is stands in.
def test_the_fill_rebuilds_the_damaged_fields_lines_from_the_other_field():
    import numpy as np
    frame = np.zeros((480, 8, 3), np.uint8)
    frame[1::2] = 100                                    # the odd field
    frame[0::2] = 20                                     # the even field
    frame[40:44:2] = 250                                 # the even field damaged on rows 40-43
    out = P.fill_field(frame, "even", 40, 43)
    assert (out[40] == 100).all() and (out[42] == 100).all()      # the even lines, from the odd ones
    assert (out[41] == frame[41]).all() and (out[43] == frame[43]).all()   # the odd field's are left
    assert (out[:40] == frame[:40]).all() and (out[44:] == frame[44:]).all()
    assert (frame[40] == 250).all()                               # a copy: the frame is not changed
    assert (P.fill_field(frame, "even", 0, 0)[0] == 100).all()    # the edge: the line below alone
    assert (P.fill_field(frame, "odd", 479, 479)[479] == 20).all()


# The detector names the rows where a line is strongest; its fainter edges lie
# beside them. The fill takes FILL_MARGIN rows either side, then grows over
# each further line of the damaged field that is unlike the other field's
# lines either side of it -- never over a picture's own edge, which is like
# the line on one side -- and says where the other field is damaged too, a
# run of its lines unlike their own field's: a field fill cannot mend that.
def test_the_fill_takes_in_the_damage_beside_the_detected_rows():
    import numpy as np
    rows = np.arange(480, dtype=float)[:, None, None]
    frame = np.broadcast_to(60 + rows * 0.3, (480, 64, 3)).copy()          # a gentle ramp
    frame[300:] += 80                                                    # a picture's edge at row 300
    for y in (200, 202):                                                 # the line the detector found
        frame[y] = 250
    for y in (208, 210):                                                 # fainter, beyond the margin
        frame[y] = 200
    frame = frame.clip(0, 255).astype(np.uint8)
    plan = P.plan_fill([frame], "even", 200, 203)
    assert plan == {"fill": [196, 210], "both": [], "both_by_frame": [[]]}
    out = P.fill_field(frame, "even", *plan["fill"])
    assert abs(int(out[208, 0, 0]) - int(out[207, 0, 0])) < 3 and abs(int(out[210, 0, 0]) - int(out[211, 0, 0])) < 3
    assert P.plan_fill([frame], "even", 290, 293)["fill"] == [286, 297]     # stops short of the edge
    clean = frame.copy()
    for y, level in ((199, 10), (201, 240), (203, 30)):                 # the odd field garbled as well
        frame[y] = level
    assert P.plan_fill([frame], "even", 200, 203)["both"] == [[199, 203]]
    plan = P.plan_fill([clean, frame], "even", 200, 203)                 # on the second frame only
    assert plan["both"] == [[199, 203]] and plan["both_by_frame"] == [[], [[199, 203]]]


# From the neighbouring frames: each is shifted to line up with the damaged
# frame -- on its clean lines, the other field's within the fill among them
# -- and the damaged field's lines are taken from them, averaged, at their
# full detail; where the other field is damaged too (lines far from the
# lined-up neighbours, not merely unlike the lines beside them), both
# fields are taken.
def test_the_neighbouring_frames_fill_the_damaged_lines_lined_up():
    import numpy as np
    rng = np.random.default_rng(3)
    scene = rng.integers(40, 200, size=(520, 760, 3)).astype(np.uint8)
    view = lambda dy, dx: scene[20 + dy:500 + dy, 20 + dx:740 + dx].copy()  # the camera moved by (dy, dx)
    before, frame, after = view(-4, 3), view(0, 0), view(2, -5)
    truth = frame.copy()
    frame[100:140:2] = 255                                          # the even field's band
    frame[121:131:2] = rng.integers(0, 255, size=(5, 720, 3))       # and the odd field garbled within it
    mean, shifts, _ = P.lined_up(frame, [before, after], "even", [96, 143])
    both = P.damaged_too(frame, mean, "even", [96, 143])
    assert both == [[121, 129]]
    mean, shifts, _ = P.lined_up(frame, [before, after], "even", [96, 143], both)
    assert [s[1:] for s in shifts] == [[4, -3], [-2, 5]]                 # each sampled back into place
    out = P.neighbour_fill(frame, mean, "even", [96, 143], both)
    assert np.abs(out[96:144].astype(int) - truth[96:144]).mean() < 1    # the scene itself, both fields
    assert (out[:96] == frame[:96]).all() and (out[144:] == frame[144:]).all()


# An event of several frames: each frame is lined up, and its other field's
# damage found, on its own -- the second frame's clean odd lines are kept,
# though the first frame's odd field is damaged on the same rows, and each
# frame has its own shifts.
def test_each_frame_of_an_event_is_filled_on_its_own():
    import numpy as np
    rng = np.random.default_rng(5)
    scene = rng.integers(40, 200, size=(520, 760, 3)).astype(np.uint8)
    view = lambda dy, dx: scene[20 + dy:500 + dy, 20 + dx:740 + dx].copy()
    before, first, second, after = view(-4, 3), view(0, 0), view(-2, -1), view(2, -5)
    truth = first.copy()
    second = (second.astype(int) + rng.integers(-8, 9, size=second.shape)).clip(0, 255).astype(np.uint8)
    first[100:140:2] = second[100:140:2] = 255                      # the even field's band, both frames
    first[121:131:2] = rng.integers(0, 255, size=(5, 720, 3))       # the odd field garbled, first frame only
    out, both, shifts, moving = P.neighbour_fills([first, second], [before, after], "even", [96, 143], [[], []])
    assert both == [[[121, 129]], []] and moving == [False, False]          # the camera moved; nothing in the picture
    assert [[s[1:] for s in per] for per in shifts] == [[[4, -3], [-2, 5]], [[2, -4], [-4, 4]]]
    assert np.abs(out[0][96:144].astype(int) - truth[96:144]).mean() < 1
    assert (out[1][97:144:2] == second[97:144:2]).all()                 # its own odd lines, untouched
    assert (out[1][96:144:2] != 255).all()
    item = {"field": "even", "fill": [96, 143], "frame": 50, "both_by_frame": both}
    assert P.fill_id(item) == f"{P.FILL_VERSION} even 96-143 both f50 121-129"
    alone = P.neighbour_fills([first, second], [], "even", [96, 143], [[[121, 129]], []])
    assert (alone[0][0] == first).all() and alone[1] == [[[121, 129]], []] and alone[2] == [[], []]
    assert alone[3] == [False, False]


def moving_thing(step, seed=13):
    """Frames 40-69 of a textured thing crossing a still background, `step`
    columns a frame."""
    import numpy as np
    rng = np.random.default_rng(seed)
    back = rng.integers(60, 120, size=(480, 144 + 29 * step, 3)).astype(np.uint8)
    thing = np.kron(rng.integers(150, 255, size=(16, 16, 3)), np.ones((4, 4, 1))).astype(np.uint8)

    def at(x):
        f = back.copy()
        f[90:154, x:x + 64] = thing
        return f
    return {f: at(40 + step * (f - 40)) for f in range(40, 70)}, rng


# Something moving between the frames either side of a damaged one -- a
# thing crossing a still background, which no shift of the whole frame
# lines up -- shows twice in their plain average, half as strong each time:
# the fill follows it to the damaged frame's moment instead, and says so,
# for a line event and a measured one alike; the measuring still judges the
# damage beside the plain average.
def test_the_fill_follows_what_moves_between_the_neighbouring_frames():
    import numpy as np
    frames, rng = moving_thing(12)
    truth = frames[55].copy()
    frame = truth.copy()
    frame[100:140:2] = 255                                          # the even field's band, over the thing
    out, both, _, moving = P.neighbour_fills([frame], [frames[54], frames[56]], "even", [96, 143], [[]])
    plain = P.neighbour_fill(frame, (frames[54].astype(np.float32) + frames[56]) / 2, "even", [96, 143], [])
    off = lambda x: np.abs(x[96:144:2, 100:300].astype(int) - truth[96:144:2, 100:300]).mean()
    assert moving == [True] and both == [[]]
    assert off(out[0]) < off(plain) / 3                             # one thing, near where it was
    item = {"field": "even", "fill": [96, 143], "frame": 55, "both_by_frame": both, "moving": True}
    assert P.fill_id(item) == f"{P.FILL_VERSION} even 96-143 moving"

    frames, rng = moving_thing(6)
    truth = frames[55].copy()
    frames[55][100:140] = rng.integers(0, 255, size=frames[55][100:140].shape)   # a band, both fields
    m = P.measure_frames(frames, 55, 1)
    assert m["run"] == [55, 1] and m["pair"] == [54, 56]
    fill = P.measured_fill(m["runs"], m["whole"])
    assert P.moved_on(m["moved"][0], fill["field"], fill["fill_by_frame"][0], fill["both_by_frame"][0])
    out = m["frames"][0]
    for a, b in fill["both_by_frame"][0]:
        out = P.neighbour_fill(out, m["means"][0], fill["field"], [a, b], [[a, b]])
    plain = frames[55].copy()
    plain[100:140] = np.rint((frames[54][100:140].astype(np.float32) + frames[56][100:140]) / 2).astype(np.uint8)
    off = lambda x: np.abs(x[100:140, 120:220].astype(int) - truth[100:140, 120:220]).mean()
    assert off(out) < off(plain) / 2


# A run of damaged lines grows over its field's fainter lines beside it: a
# band of damage is fainter at its edges than at its middle. A line alone,
# or lines a little above the typical, are not damage.
def test_a_damaged_run_grows_over_its_fainter_edges():
    import numpy as np
    score = np.full(480, 5.0)
    score[201:212:2] = 40                                           # the band's middle, odd lines
    score[191:201:2] = score[213:219:2] = 14                        # its fainter edges
    score[300] = score[302] = 8
    score[100] = 60
    assert P.far_lines(score, 5.0) == [[], [[191, 217]]]


# A measured finding is filled on the field with more damaged lines: whole
# where it is damaged as a whole, or where its rows come to WHOLE_FIELD_ROWS;
# else on its runs, widened and merged where they meet. The other field's
# damage is named where it is.
def test_a_measured_finding_is_filled_on_its_damaged_field():
    fill = P.measured_fill([[[], []], [[[100, 110]], [[300, 310]]]], [[True, False], [False, False]])
    assert fill == {"field": "even", "fill_by_frame": [[[0, 479]], [[96, 114]]],
                    "both_by_frame": [[], [[296, 314]]], "found": True}
    assert P.measured_fill([[[[10, 20], [26, 30]], []]], [[False, False]])["fill_by_frame"] == [[[6, 34]]]
    many = [[a, a + 20] for a in range(1, 470, 30)]
    assert P.measured_fill([[[], many]], [[False, False]]) == {
        "field": "odd", "fill_by_frame": [[[0, 479]]], "both_by_frame": [[]], "found": True}
    assert P.measured_fill([[[], []]], [[False, False]]) == {
        "field": "even", "fill_by_frame": [[]], "both_by_frame": [[]], "found": False}


def moving_scene(down=1, along=2, seed=7):
    """Frames 40-69 of a textured scene the camera drifts across, `down`
    lines down and `along` columns along each frame."""
    import numpy as np
    rng = np.random.default_rng(seed)
    scene = rng.integers(40, 200, size=(max(560, 520 + 30 * down), max(280, 220 + 30 * along), 3)).astype(np.uint8)
    return {f: scene[down * (f - 40) + 20:down * (f - 40) + 500, along * (f - 40) + 10:along * (f - 40) + 210].copy()
            for f in range(40, 70)}, rng


# A spike or corrupt event names no field: measured against the frames
# beside it, its damage is found to be one field, damaged as a whole, over
# two frames though the finding names one -- the run goes on until a clean
# frame either side, and that pair, lined up (a line at a time: the camera
# moved by one), is what it is measured against and filled from. A band in
# both fields is found in both, and the neighbouring frames' fill takes
# both there. The search for a clean frame goes up to BRACKET_REACH frames
# out; a side without one is left out, its damaged frames never taken
# instead -- with none either side, the frames next to the run stand in, and
# are said to. (Frames damaged in the same field
# one after another are judged with a camera that moves along alone: moved
# by a line, one's clean lines meet the other's damaged ones, and lines of
# a texture as random as this one have nothing else in common.)
def test_a_measured_finding_finds_its_frames_field_and_clean_pair():
    import numpy as np
    frames, rng = moving_scene()
    truth = {f: x.copy() for f, x in frames.items()}
    for f in (54, 55):
        frames[f][0::2] = rng.integers(0, 255, size=frames[f][0::2].shape)       # the even field, garbled
    m = P.measure_frames(frames, 55, 1)
    assert m["run"] == [54, 2] and m["pair"] == [53, 56] and m["clean"] == [True, True]
    assert m["whole"] == [[True, False], [True, False]] and all(not runs[1] for runs in m["runs"])
    assert [s[1:] for s in m["shifts"][0]] == [[1, 2], [-2, -4]]                 # a line at a time
    fill = P.measured_fill(m["runs"], m["whole"])
    assert fill["field"] == "even" and fill["fill_by_frame"] == [[[0, 479]], [[0, 479]]]
    assert fill["both_by_frame"] == [[], []]
    out = P.neighbour_fill(m["frames"][1], m["means"][1], "even", [0, 479], [])
    assert np.abs(out[8:464, 40:160].astype(int) - truth[55][8:464, 40:160]).max() == 0

    for f in (60, 61):
        frames[f][200:240] = rng.integers(0, 255, size=frames[f][200:240].shape)  # a band, both fields
    m = P.measure_frames(frames, 61, 1)
    assert m["run"] == [60, 2] and m["pair"] == [59, 62]
    assert m["runs"] == [[[[200, 238]], [[201, 239]]]] * 2
    fill = P.measured_fill(m["runs"], m["whole"])
    assert fill["fill_by_frame"] == [[[196, 242]]] * 2 and fill["both_by_frame"] == [[[197, 243]]] * 2
    out = m["frames"][0]
    for a, b in fill["fill_by_frame"][0]:
        out = P.neighbour_fill(out, m["means"][0], fill["field"], [a, b], [])
    for a, b in fill["both_by_frame"][0]:
        out = P.neighbour_fill(out, m["means"][0], fill["field"], [a, b], [[a, b]])
    assert (out[196:244, 40:160] == truth[60][196:244, 40:160]).all()

    def garbled(over):
        got, rng = moving_scene(down=0)
        for f in over:
            got[f][0::2] = rng.integers(0, 255, size=got[f][0::2].shape)
        return got
    m = P.measure_frames(garbled(range(43, 49)), 48, 1)      # the clean frame six frames out
    assert m["run"] == [43, 6] and m["pair"] == [42, 49] and m["clean"] == [True, True]
    m = P.measure_frames(garbled(range(41, 49)), 48, 1)      # none within BRACKET_REACH before
    assert m["run"] == [48, 1] and m["pair"] == [49] and m["clean"] == [True]
    m = P.measure_frames(garbled(range(41, 56)), 48, 1)      # none either side
    assert m["run"] == [48, 1] and m["pair"] == [47, 49] and m["clean"] == [False, False]
    m = P.measure_frames(moving_scene()[0], 40, 1)           # the capture's first frame: none before it
    assert m["pair"] == [41] and m["clean"] == [True]


# A frame beside a finding is judged against the frames further out, never
# the one further in -- and against both of them. Damage held the same over
# frames -- a still picture's band, a deck repeating a frame -- looks clean
# beside itself, so a hold is followed both ways, across the finding too,
# and judged against the frames where it ends: unlike them, it is damage,
# and the run takes it in. A picture held clean is like them, and not.
def test_damage_held_the_same_over_frames_is_one_run():
    frames, rng = moving_scene(down=0, along=0)
    band = rng.integers(0, 255, size=frames[54][200:240].shape)

    def held(over, scene=frames):
        got = {f: x.copy() for f, x in scene.items()}
        for f in over:
            got[f][200:240] = band
        return got
    m = P.measure_frames(held((54, 55)), 55, 1)
    assert m["run"] == [54, 2] and m["pair"] == [53, 56] and m["clean"] == [True, True]
    assert m["runs"] == [[[[200, 238]], [[201, 239]]]] * 2
    m = P.measure_frames(held((53, 54, 55)), 55, 1)
    assert m["run"] == [53, 3] and m["pair"] == [52, 56]
    m = P.measure_frames(held((52, 53, 54, 55)), 55, 1)
    assert m["run"] == [52, 4] and m["pair"] == [51, 56]
    m = P.measure_frames(held((55, 56, 57, 58)), 55, 1)
    assert m["run"] == [55, 4] and m["pair"] == [54, 59]
    m = P.measure_frames(held(range(52, 59)), 55, 1)                  # held across the finding, both ways
    assert m["run"] == [52, 7] and m["pair"] == [51, 59] and m["clean"] == [True, True]
    window = {f: x for f, x in held(range(48, 57)).items() if f >= 49}
    m = P.measure_frames(window, 55, 1)                              # held past the frames read
    assert m["run"] == [49, 8] and m["pair"] == [57] and m["clean"] == [True]
    panning, _ = moving_scene(down=0, along=6)                       # 42 columns from the hold's start to its end
    window = {f: x for f, x in held(range(52, 59), panning).items() if f >= 52}
    m = P.measure_frames(window, 55, 1)                              # judged where it ends, seven frames on
    assert m["run"] == [52, 7] and m["pair"] == [59] and m["clean"] == [True]

    moving, _ = moving_scene()
    moving[54] = moving[55].copy()                                    # the camera paused: f54 held as f55
    m = P.measure_frames(held((55,), moving), 55, 1)
    assert m["run"] == [55, 1] and m["pair"] == [54, 56]


# A stretch of tape damaged frame after frame -- a band over three frames,
# each later frame with small damage of its own elsewhere -- has no frame
# clean all over within BRACKET_REACH after it: the run still goes on over
# the band, to the first frame clean on the band's rows, and is filled from
# the clean side alone, never from a frame found damaged.
def test_a_band_in_a_damaged_stretch_is_one_run_from_the_clean_side():
    frames, rng = moving_scene(down=0, along=0)
    for f in (55, 56, 57):
        frames[f][200:240] = rng.integers(0, 255, size=frames[f][200:240].shape)
    for f, a in zip(range(58, 63), (300, 80, 340, 120, 380)):
        frames[f][a:a + 6:2] = rng.integers(0, 255, size=frames[f][a:a + 6:2].shape)
    m = P.measure_frames(frames, 55, 1)
    assert m["run"][0] == 55 and m["run"][1] >= 3 and m["pair"] == [54] and m["clean"] == [True]
    assert m["runs"][:3] == [[[[200, 238]], [[201, 239]]]] * 3


# A finding's detected rows are known damage: measured from them, a faint
# band they are the strongest rows of -- rolling over three frames, fainter
# than damage is otherwise looked for -- is followed out to its edges in
# both fields, the frames beside it found damaged on those rows, and the
# clean frames past them taken to fill from. Without the rows, the faint
# frames beside it pass for clean and are filled from.
def test_a_faint_band_is_measured_from_its_detected_rows():
    import numpy as np
    frames, rng = moving_scene(down=0, along=0)
    for f, (a, b) in ((54, (112, 122)), (55, (112, 132)), (56, (120, 132))):
        noise = rng.integers(-25, 26, size=frames[f][a:b].shape)
        frames[f][a:b] = np.clip(frames[f][a:b].astype(int) + noise, 0, 255).astype(np.uint8)
    plain = P.measure_frames(frames, 55, 1)
    assert plain["pair"] == [54, 56] and plain["runs"] == [[[], []]]
    m = P.measure_frames(frames, 55, 1, seeds=(128, 129))
    assert m["run"] == [54, 3] and m["pair"] == [53, 57] and m["clean"] == [True, True]
    rows = [{y for runs in frame for a, b in runs for y in range(a, b + 1, 2)} for frame in m["runs"]]
    assert set(range(114, 121)) <= rows[0] and set(range(114, 131)) <= rows[1] and set(range(122, 131)) <= rows[2]


# Detected rows spanning two damaged stretches -- a band's top and bottom,
# the picture between them clean -- are grown each on its own: the clean
# rows between them are never taken for damage, nor the frames beside the
# band judged on them.
def test_stretches_apart_within_the_detected_rows_are_grown_apart():
    import numpy as np
    score = np.full(480, 3.0)
    score[196:216] = score[400:414] = 20.0
    score[216:220] = 8.0                                     # a fainter edge, grown over
    score[300:302] = 20.0                                    # a pair of lines on their own
    score[150:160] = 20.0                                    # damage outside the detected rows, unreached
    grown = P.grown_from(score, 3.0, (204, 407))
    assert P.merged([[y, y] for y in np.flatnonzero(grown).tolist()]) == [[196, 219], [300, 301], [400, 413]]
    assert not P.grown_from(score, 3.0, (240, 280)).any()


# Asked for (m), a finding's damage is followed on past where the clean
# pair's plain average shows it: things crossing the picture between the
# frames either side keep their plain average far from every frame, and a
# fainter smear below a band passes for that; beside their picture
# following the things, judged against the frame's quiet line, it is
# damage, and the band and the smear are filled together.
def test_an_asked_finding_is_followed_past_its_fainter_damage():
    import numpy as np
    rng = np.random.default_rng(17)
    wide, step = 256, 6
    w = 2 * (wide + 29 * step) + 80
    back = rng.integers(60, 120, size=(480, w, 3)).astype(np.uint8)
    things = [np.kron(rng.integers(130, 255, size=(16, wide // 4, 3)), np.ones((4, 4, 1))).astype(np.uint8)
              for _ in range(7)]

    def at(f):
        out = back.copy()
        for k, thing in enumerate(things):                          # one over another, crossing both ways
            x = w // 2 - wide // 2 + (step if k % 2 else -step) * (f - 40)
            out[20 + 64 * k:84 + 64 * k, x:x + wide] = thing
        return out
    frames = {f: at(f) for f in range(40, 70)}
    frames[55][200:230] = rng.integers(0, 255, size=frames[55][200:230].shape)          # the band
    smear = rng.integers(-12, 13, size=frames[55][230:330].shape)
    frames[55][230:330] = np.clip(frames[55][230:330].astype(int) + smear, 0, 255).astype(np.uint8)
    plain = P.measure_frames(frames, 55, 1)
    assert plain["run"] == [55, 1] and plain["runs"] == [[[[200, 228]], [[201, 229]]]]
    m = P.measure_frames(frames, 55, 1, seeds=(200, 229))
    assert m["run"] == [55, 1] and m["pair"] == [54, 56]
    assert m["runs"] == [[[[200, 328]], [[201, 329]]]]                       # the band, and the smear below it


# A frame across a scene change from the damaged one is another picture: it
# is never taken to fill from, and the search stops there
# -- a measured finding's or a line's -- and a finding spanning one is parted
# by it: each frame measured against, and filled from, only the clean frame
# on its own side.
def test_a_frame_across_a_scene_change_is_not_filled_from(tmp_path, monkeypatch):
    import numpy as np
    frames, rng = moving_scene(down=0, along=0)
    other, _ = moving_scene(down=0, along=0, seed=9)
    for f in range(40, 50):
        frames[f] = other[f]                                          # scene A up to 49, B from 50
    truth = {f: x.copy() for f, x in frames.items()}
    for f in (49, 50):
        frames[f][200:240] = rng.integers(0, 255, size=frames[f][200:240].shape)
    m = P.measure_frames(frames, 50, 1)
    assert m["run"] == [50, 1] and m["pair"] == [51] and m["clean"] == [True]
    m = P.measure_frames(frames, 49, 2)                               # the finding spans the change
    assert m["pair"] == [48, 51] and m["refs"] == [[48], [51]]
    for j, f in enumerate((49, 50)):
        out = P.neighbour_fill(m["frames"][j], m["means"][j], "even", [196, 243], [[196, 243]])
        assert (out[196:244] == truth[f][196:244]).all()             # each from its own scene
    # Faint damage over both, grown from its detected rows: each frame's
    # band against the clean frame on its own side.
    faint = {f: x.copy() for f, x in truth.items()}
    for f in (49, 50):
        noise = rng.integers(-25, 26, size=faint[f][200:240].shape)
        faint[f][200:240] = np.clip(faint[f][200:240].astype(int) + noise, 0, 255).astype(np.uint8)
    m = P.measure_frames(faint, 49, 2, seeds=(218, 219))
    rows = [{y for runs in frame for a, b in runs for y in range(a, b + 1, 2)} for frame in m["runs"]]
    assert m["refs"] == [[48], [51]] and all(set(range(202, 238)) <= r for r in rows)
    pytest.importorskip("PIL")
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.668", "frame": 50, "frames": 1, "shown": 50, "type": "line",
            "rows": [200, 203], "field": "even", "measured": False, "dv": "/x/t.dv", "pair": "p.jpg", "zoomed": "z.png"}
    P.write_stills(item, str(tmp_path))
    assert item["neighbours"] == [51]                                  # a line's frame either side, too
    assert item["fill_id"].endswith(" from f51")                       # and a verdict on both sides is not on it
    clean = dict(item, frame=60, shown=60, pair="q.jpg", zoomed="y.png")
    for key in ("neighbours", "fill_id"):
        clean.pop(key)
    P.write_stills(clean, str(tmp_path))
    assert clean["neighbours"] == [59, 61] and " from " not in clean["fill_id"]


# A finding with no rows of its own -- a spike, the whole frame -- asked for
# is grown from the rows its measuring finds damaged: the frames beside it
# faintly damaged on those rows are found so, and clean ones filled from.
def test_a_whole_frame_finding_asked_for_is_grown_from_its_damage(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    import numpy as np
    frames, rng = moving_scene(down=0, along=0)
    frames[55][200:240] = rng.integers(0, 255, size=frames[55][200:240].shape)
    for f in (54, 56):
        noise = rng.integers(-25, 26, size=frames[f][200:240].shape)
        frames[f][200:240] = np.clip(frames[f][200:240].astype(int) + noise, 0, 255).astype(np.uint8)
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])

    def drawn(**more):
        item = dict({"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55,
                     "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
                     "pair": "p.jpg", "zoomed": "z.png"}, **more)
        P.write_stills(item, str(tmp_path))
        return item
    plain = drawn()
    assert plain["neighbours"] == [54, 56] and not plain.get("grown")
    asked = drawn(asked=True)
    assert asked["grown"] and asked["neighbours"] == [53, 57] and asked["run"] == [54, 3]
    assert " grown" in asked["fill_id"]


# A line is far only if it is far however the frames are lined up: by the
# shift that lines each up best, which may be odd (the picture moved by a
# line, each field meeting the other), and by the best even one (each field
# meeting itself). A part of the picture that is like the frame beside it
# only field to field -- in motion, the fields a field's time apart -- is
# not damage.
def test_lines_near_by_an_even_shift_are_not_damage():
    import numpy as np
    rng = np.random.default_rng(11)
    frame = rng.integers(40, 200, size=(480, 200, 3)).astype(np.uint8)
    ref = np.empty_like(frame)
    ref[1:], ref[0] = frame[:-1], frame[0]                          # the camera moved down a line
    ref[200:240] = frame[200:240]                                   # but there, the picture field to field
    score, _, shifts, _ = P.apart_from(frame, [ref], [1], P.MEASURE_ROWS)
    assert shifts[0][1:] == [1, 0]                                  # the fill is lined up the best way
    assert P.far_lines(score, min(P.typical_lines(score))) == [[], []]
    m = P.MEASURE_MARGIN
    by_best = np.abs(frame[:, m:-m].astype(int) - P.shifted(ref, 1, 0)[:, m:-m].astype(int)).mean(axis=(1, 2))
    assert (by_best[200:239] > 30).all()                            # by the best shift alone, far


# Drawn, a measured finding's item says what was found -- its frames, the
# pair it was filled from, its field and rows frame by frame -- and its fill
# id names them; a finding on a frame with nothing found changes nothing.
def test_a_measured_finding_is_drawn_with_what_was_found(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    frames, rng = moving_scene()
    for f in (54, 55):
        frames[f][0::2] = rng.integers(0, 255, size=frames[f][0::2].shape)
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55,
            "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png"}
    P.write_stills(item, str(tmp_path))
    assert (item["run"], item["neighbours"], item["clean"], item["field"]) == ([54, 2], [53, 56], [True, True], "even")
    assert item["fill_by_frame"] == [[[0, 479]], [[0, 479]]] and item["whole"] and item["found"]
    assert item["fill_id"] == f"{P.FILL_VERSION} even 0-479 from f53 f56"
    assert item["pairs"] == ["p_f54.jpg", "p_f55.jpg"]                # a side-by-side still for each frame
    assert all((tmp_path / name).exists() for name in item["pairs"]) and (tmp_path / "z.png").exists()
    clean = dict(item, key="c", frame=45, shown=45, field="", pair="c.jpg", zoomed="c.png")
    for key in ("run", "fill", "fill_by_frame", "both_by_frame", "found", "neighbours"):
        clean.pop(key)
    P.write_stills(clean, str(tmp_path))
    assert clean["run"] == [45, 1] and not clean["found"] and clean["fill_by_frame"] == [[]]
    assert clean["fill"] == [0, 479] and not clean["whole"]


# Rows you marked on a frame (dragged over it on the page) are kept by
# finding and frame, each run as marked and read merged, and cleared frame
# by frame. A build fills them in both fields from the clean pair -- damage
# the measuring did not find -- and marks them beside the frame in their own
# colour; rows on a frame no longer among those measured are kept apart,
# with why.
def test_rows_marked_by_hand_are_filled_in_both_fields(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    import numpy as np
    from PIL import Image
    d = str(tmp_path)
    assert P.write_hand_rows(d, "k", "t", 55, [300, 310]) == [[300, 310]]
    assert P.write_hand_rows(d, "k", "t", 55, [305, 320]) == [[300, 320]]          # runs that meet, merged
    assert P.write_hand_rows(d, "k", "t", 54, [10, 12]) == [[10, 12]]
    assert P.read_hand_rows(d) == {"k": {54: [[10, 12]], 55: [[300, 320]]}}
    assert len(P.read_hand_lines(d)) == 3 and all(r["marked_at"] for r in P.read_hand_lines(d))
    assert P.write_hand_rows(d, "k", "t", 54, None) == [] and P.read_hand_rows(d) == {"k": {55: [[300, 320]]}}
    with pytest.raises(ValueError):
        P.write_hand_rows(d, "k", "t", 55, [470, 480])                            # below the picture
    frames, rng = moving_scene()
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55,
            "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png", "hand": P.read_hand_rows(d)["k"]}
    P.write_stills(item, d)
    assert item["run"] == [55, 1] and item["neighbours"] == [54, 56] and "hand" not in item
    assert item["hand_by_frame"] == [[[300, 320]]] and item["both_by_frame"] == [[[300, 320]]] and item["found"]
    assert " both 300-320 " in item["fill_id"] and "hand_unfilled" not in item
    still = np.asarray(Image.open(tmp_path / "p.jpg").convert("RGB")).astype(int)
    tick = still[P.cu.LABEL_BAND + 310, P.MARK_MARGIN // 2]
    assert tick[0] < 80 and tick[1] > 150 and tick[2] > 200                    # their own colour
    gone = dict(item, key="g", pair="g.jpg", zoomed="g.png", hand={55: [[300, 320]], 69: [[10, 20]]})
    P.write_stills(gone, d)
    assert gone["hand_unfilled"] == {"69": f"it is more than {P.BRACKET_REACH} frames from the finding's"}
    assert gone["hand_by_frame"] == [[[300, 320]]]


# Rows you marked are known damage when the clean frames are chosen: faint
# damage on them over the frames either side, too faint to be found, keeps
# those frames from being filled from -- they join the run, and the clean
# frames past them are taken. A frame marked is one of the run itself,
# never filled from, damaged or not.
def test_marked_rows_choose_the_clean_frames_to_fill_from():
    import numpy as np
    frames, rng = moving_scene()
    for f in (54, 55, 56):
        noise = rng.integers(-12, 13, size=frames[f][300:321].shape)
        frames[f][300:321] = np.clip(frames[f][300:321].astype(int) + noise, 0, 255).astype(np.uint8)
    assert P.measure_frames(frames, 55, 1)["pair"] == [54, 56]                  # too faint to be found
    m = P.measure_frames(frames, 55, 1, marked={55: [[300, 320]]})
    assert m["run"] == [54, 3] and m["pair"] == [53, 57] and m["clean"] == [True, True]
    rows = [{y for runs in frame for a, b in runs for y in range(a, b + 1)} for frame in m["runs"]]
    assert all(set(range(302, 319)) <= r for r in rows)                        # found on every frame there
    m = P.measure_frames(frames, 55, 1, marked={58: [[10, 20]]})
    assert m["run"][0] + m["run"][1] - 1 >= 58 and 58 not in m["pair"]


# A frame marked past one that cannot be read is not reached: the run never
# spans a frame it cannot measure, and the mark is kept apart, with why --
# as is one marked beyond BRACKET_REACH; a nearer one still joins the run.
def test_a_marked_frame_past_an_unreadable_one_is_kept_apart(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    frames, rng = moving_scene()
    frames[56] = None
    m = P.measure_frames(frames, 55, 1, marked={58: [[100, 120]], 54: [[10, 20]]})
    assert m["apart"] == {58: "f56, between it and the finding's, could not be read"}
    assert m["run"] == [54, 2] and 54 not in m["pair"]
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55,
            "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png", "hand": {58: [[100, 120]], 56: [[1, 9]], 70: [[30, 40]]}}
    P.write_stills(item, str(tmp_path))
    assert item["hand_unfilled"] == {"56": "that frame could not be read",
                                     "58": "f56, between it and the finding's, could not be read",
                                     "70": f"it is more than {P.BRACKET_REACH} frames from the finding's"}


# A frame marked with nothing to fill it from -- across a scene change from
# the clean frame, the frame on its own side unreadable -- keeps its rows
# apart, unfilled, with why: never said to be filled, and still an entry of
# its own on the page, where the reason is given.
def test_marked_rows_with_nothing_to_fill_them_from_are_kept_apart(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    frames, rng = moving_scene(down=0, along=0)
    other, _ = moving_scene(down=0, along=0, seed=9)
    for f in range(40, 50):
        frames[f] = other[f]                                          # scene A up to 49, B from 50
    frames[48] = None                                                 # unreadable
    frames[50][200:240] = rng.integers(0, 255, size=frames[50][200:240].shape)
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.668", "frame": 50, "frames": 1, "shown": 50,
            "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png", "hand": {49: [[100, 120]], 50: [[300, 310]]}}
    P.write_stills(item, str(tmp_path))
    assert item["run"][0] == 49 and item["refs_by_frame"][0] == []
    assert item["hand_unfilled"] == {"49": "no frame on its side of a scene change could be read to fill it from"}
    assert item["hand_by_frame"][0] == [] and [300, 310] in item["hand_by_frame"][1]
    assert item["pair_frames"] == [49, 50]                            # seen, with why, on a still of its own

# A finding with rows marked on it is measured at the build, for the rows to
# be filled from its clean pair -- a line event too -- and rows that could
# not be filled are said to be. Another finding on the same frame keeps its
# plain fill: neither frame it fills from, the one either side, is marked.
def test_a_build_measures_a_finding_with_rows_marked(tmp_path, monkeypatch):
    d = tmp_path / "previews"
    d.mkdir()
    line = {"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55, "type": "line",
            "rows": [100, 101], "field": "even", "measured": False, "dv": "/x/t.dv", "pair": "p.jpg", "zoomed": "z.png"}
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([dict(line), dict(line, key="o", time="00:00:02.000")], {}))
    drawn = {}

    def draw(item, out):
        drawn[item["key"]] = (item["measured"], item.get("hand"), item.get("reference_hand"))
        item.pop("hand", None)
        item.update(pair_frames=[55], pairs=["p.jpg"], fill_id="f")
        if item["key"] == "k":
            item["hand_unfilled"] = {"57": "that frame is no longer among those measured damaged"}
    monkeypatch.setattr(P, "write_stills", draw)
    monkeypatch.setattr(P.cu, "stills_dir", lambda root, tape: str(tmp_path))
    P.write_hand_rows(str(d), "k", "t", 55, [200, 210])
    P.write_hand_rows(str(d), "k", "t", 57, [5, 9])
    said = []
    assert P.build(str(tmp_path), str(d), log=said.append) == 0
    marked = {55: [[200, 210]], 57: [[5, 9]]}
    assert drawn == {"k": (True, marked, marked), "o": (False, None, None)}
    assert any("00:00:01.835: the rows you marked on f57 are not filled -- that frame is no longer" in x for x in said)
    assert [i.get("hand_unfilled") for i in json.loads((d / "items.json").read_text())] == [
        {"57": "that frame is no longer among those measured damaged"}, None]          # for the page to say


# A line event as wide as a band keeps its field and its own fill, and the
# damage measured beside the frames either side is added: rows the detector
# did not name are filled too, and nothing it did name is lost.
def test_a_wide_line_is_measured_in_its_own_field(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    frames, rng = moving_scene()
    for a, b in ((100, 141), (300, 321)):                           # the second band the detector missed
        frames[55][a:b:2] = rng.integers(0, 255, size=frames[55][a:b:2].shape)
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55,
            "type": "line", "rows": [100, 140], "field": "even", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png"}
    P.write_stills(item, str(tmp_path))
    assert item["field"] == "even" and item["run"] == [55, 1] and item["neighbours"] == [54, 56]
    (fills,) = item["fill_by_frame"]
    assert any(a <= 96 and b >= 144 for a, b in fills)                # its own rows, widened
    assert any(a <= 300 and b >= 320 for a, b in fills)               # and the band it missed
    assert item["both_by_frame"] == [[]]


# Each frame a finding would repair is looked at apart -- but a frame in
# its run with nothing found to fill, between two that have, is no frame to
# repair: it is seen in the magnified rows, not as an entry of its own.
def test_only_the_frames_to_repair_are_entries(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    frames, rng = moving_scene()
    for f in (54, 56):
        frames[f][100:141:2] = rng.integers(0, 255, size=frames[f][100:141:2].shape)
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    item = {"key": "k", "tape": "t", "time": "00:00:01.802", "frame": 54, "frames": 1, "shown": 54,
            "type": "spike", "rows": [0, 479], "field": "", "measured": True, "dv": "/x/t.dv",
            "pair": "p.jpg", "zoomed": "z.png"}
    P.write_stills(item, str(tmp_path))
    assert item["run"] == [54, 3] and item["fill_by_frame"][1] == [] and item["pair_frames"] == [54, 56]
    parts = P.frames_of(item)
    assert [(i["key"], i["part"], i["shown"], i["pair"]) for i in parts] == [
        ("k f54", [1, 2], 54, "p_f54.jpg"), ("k f56", [2, 2], 56, "p_f56.jpg")]
    assert all((tmp_path / i["pair"]).exists() for i in parts) and not (tmp_path / "p_f55.jpg").exists()


# The frames to look at apart are those with something to fill a
# television shows: not one with nothing found, nor one damaged only in the
# overscan; a finding with none is looked at on its shown frame.
def test_the_frames_to_repair_leave_out_the_overscan():
    fills = [[[0, 5]], [], [[58, 70]], [[470, 479]], [[200, 210]]]
    both = [[], [], [], [], [[4, 6]]]
    assert P.to_repair(fills, both, 0) == [2, 4]
    assert P.to_repair([[[0, 5]], []], [[], [[470, 479]]], 1) == [1]
    assert P.to_repair([[], [[30, 40]]], [[], []], 0) == [1]


# A finding's verdict comes from its frames': not reviewed while any frame
# is not, whatever the others say; a frame with nothing to repair set
# aside; then needs a recapture or splice if any frame does, can't tell if
# any can't, else the one way all were good, or each its own way.
def test_a_findings_verdict_comes_from_every_frame():
    parts = [{"key": "k f1", "fill_id": "x"}, {"key": "k f2", "fill_id": "x"}]
    said = lambda *v: {p["key"]: {"verdict": x, "fill": "x"} for p, x in zip(parts, v)}
    assert P.finding_verdict(said("frames", "frames"), parts) == "frames"
    assert P.finding_verdict(said("frames", "field"), parts) == "mixed"
    assert P.finding_verdict(said("frames", ""), parts) == ""
    assert P.finding_verdict(said("field", "unsure"), parts) == "unsure"
    assert P.finding_verdict(said("unsure", "needs"), parts) == "needs"
    assert P.finding_verdict(said("needs", ""), parts) == P.finding_verdict(said("unsure", ""), parts) == ""
    # A frame with nothing to repair is set aside; every frame so, nothing.
    assert P.finding_verdict(said("nothing", "field"), parts) == "field"
    assert P.finding_verdict(said("nothing", "needs"), parts) == "needs"
    assert P.finding_verdict(said("nothing", "nothing"), parts) == "nothing"
    assert P.finding_verdict(said("nothing", ""), parts) == ""


# A repair already made on the capture -- a dv_replace_frames.sh folder beside
# it -- is found, with when, where to and how.
def test_an_earlier_repair_is_found(tmp_path):
    dv = tmp_path / "hi8_t.dv"
    dv.write_bytes(b"")
    folder = tmp_path / "hi8_t.dv-repair_20260916_085500"
    folder.mkdir()
    (folder / "repair_record.json").write_text(json.dumps({
        "original_start_frame": 50307, "original_end_frame": 50307, "repaired_at": "2026-09-16T16:08:50+00:00",
        "output": str(tmp_path / "hi8_t_repaired.dv")}))
    (folder / "synthesis_record.json").write_text(json.dumps({"method": "same field of prev/next frames"}))
    assert P.earlier_repairs(str(dv)) == [{"first": 50307, "last": 50307, "at": "2026-09-16",
                                          "output": str(tmp_path / "hi8_t_repaired.dv"),
                                          "how": "same field of prev/next frames"}]


# A finding is previewed when a fill could mend it -- a line or field event
# on named rows of one field, up to three frames, or a band, spike or corrupt
# event, which names no field -- measured when it is drawn; without rows,
# the whole frame -- or a line event as wide as a band (MEASURED_LINE_ROWS),
# measured too, in its own field, as is anything you marked in a
# glitches.tsv -- a mark with nothing detected on it, measured whole, or a
# finding a mark fell on, whatever it proposes, in the overscan or not; not
# a mark made on another capture and not found on this one -- and it is not
# decided ignore: decided splice, recapture or
# repair, or with nothing decided proposing one. The overscan is left out,
# and named, unless decided repair; a blank frame is not a fill's.
def test_the_findings_a_fill_could_mend_are_chosen(tmp_path, monkeypatch):
    def row(t, frame, action="repair", kind="line", rows="100-101", field="even", frames="1"):
        return {"tape": "hi8_t", "dv_time": t, "dv_frame": str(frame), "type": kind, "rows": rows, "field": field,
                "frames": frames, "action": action, "verdict": "on DVD", "shown_frame": "", "donor": ""}
    rows = [row("00:00:01.000", 30), row("00:00:02.000", 60, "recapture"), row("00:00:03.000", 90),
            row("00:00:04.000", 120, kind="band", field=""), row("00:00:05.000", 150, frames="4"),
            row("00:00:06.000", 180, rows="0-3"), row("00:00:07.000", 210, rows="466-469"),
            row("00:00:08.000", 240, field=""), row("00:00:09.000", 270, "inspect"),
            row("00:00:10.000", 300, "splice"), row("00:00:11.000", 330, "minor"),
            row("00:00:12.000", 360, "recapture", kind="spike", rows="", field="", frames="3"),
            row("00:00:13.000", 390, kind="corrupt", rows="", field=""),
            row("00:00:14.000", 420, kind="blank", rows="", field=""),
            row("00:00:15.000", 450, kind="corrupt", rows="", field="", frames="4"),
            row("00:00:16.000", 480, kind="band", rows="470-479", field=""),
            row("00:00:17.000", 510, rows="100-131"), row("00:00:18.000", 540, rows="100-130"),
            dict(row("00:00:19.000", 570, "missed", kind="mark", rows="", field=""), source='glitches.tsv 00:00:19.000: "x"'),
            dict(row("00:00:20.000", 600, "missed", kind="mark", rows="", field=""), source='glitches.tsv 00:00:20.000: "y"'),
            dict(row("00:00:21.000", 630, "minor"), source="full scan; glitches.tsv 00:00:21.000: z"),
            dict(row("00:00:22.000", 660, "minor", rows="0-1"), source="full scan; glitches.tsv 00:00:22.000: z"),
            dict(row("00:00:23.000", 690, "missed", kind="mark", rows="", field=""),
                 source=f'glitches.tsv 00:00:23.000: "w" (marked at 00:00:23.000 on other.dv, {P.bf.MARK_UNLOCATED})')]
    decided = {P.bf.item_key(rows[0]): P.bf.Decision(("ignore",), ""),
               P.bf.item_key(rows[1]): P.bf.Decision(("recapture", "repair"), ""),
               P.bf.item_key(rows[2]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[5]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[6]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[8]): P.bf.Decision(("misaligned",), ""),
               P.bf.item_key(rows[12]): P.bf.Decision(("ignore",), ""),
               P.bf.item_key(rows[19]): P.bf.Decision(("ignore", "misaligned"), "")}
    monkeypatch.setattr(P.bf, "listed_rows", lambda root: rows)
    monkeypatch.setattr(P.bf, "shared_decisions", lambda root: decided)
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: "/x/hi8_t.dv")
    items, left = P.candidates(str(tmp_path))
    assert [i["time"] for i in items] == ["00:00:02.000", "00:00:03.000", "00:00:04.000", "00:00:06.000",
                                          "00:00:07.000", "00:00:10.000", "00:00:12.000", "00:00:17.000",
                                          "00:00:18.000", "00:00:19.000", "00:00:21.000", "00:00:22.000"]
    assert [i["decided"] for i in items] == ["recapture,repair", "repair", "", "repair", "repair"] + [""] * 7
    assert [(r["dv_time"], why, marks) for r, why, marks in left] == [("00:00:16.000", "overscan at the bottom", ())]
    assert items[0]["pair"] == "00-00-02.000_line_100-101_pair.jpg" and items[0]["dv"] == "/x/hi8_t.dv"
    assert [(i["measured"], i["field"], i["rows"]) for i in items] == [
        (False, "even", [100, 101]), (False, "even", [100, 101]), (True, "", [100, 101]),
        (False, "even", [0, 3]), (False, "even", [466, 469]),
        (False, "even", [100, 101]), (True, "", [0, 479]), (True, "even", [100, 131]), (False, "even", [100, 130]),
        (True, "", [0, 479]), (True, "even", [100, 101]), (True, "even", [0, 1])]
    assert [i["marked"] for i in items] == [False] * 9 + [True] * 3
    assert items[6]["frames"] == 3 and items[6]["pair"] == "00-00-12.000_spike_0-479_pair.jpg"


# A finding you decided repair that no fill can mend is named with why,
# never dropped unsaid; one only proposing a repair, or decided ignore, is not.
def test_a_decided_repair_with_no_fill_is_named_with_why():
    def row(t, frame, kind="line", field="even", frames="1"):
        return {"tape": "hi8_t", "dv_time": t, "dv_frame": str(frame), "type": kind, "rows": "100-101",
                "field": field, "frames": frames, "action": "repair", "verdict": "on DVD", "shown_frame": "",
                "donor": ""}
    rows = [row("00:00:01.000", 30, frames="5"), row("00:00:02.000", 60, frames="5"),
            row("00:00:03.000", 90, kind="freeze", field=""), row("00:00:04.000", 120, frames="5"),
            row("00:00:05.000", 150, frames="x")]
    decided = {P.bf.item_key(rows[0]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[2]): P.bf.Decision(("recapture", "repair"), ""),
               P.bf.item_key(rows[3]): P.bf.Decision(("ignore",), ""),
               P.bf.item_key(rows[4]): P.bf.Decision(("repair",), "")}
    chosen, left = P.bf.fill_candidates(rows, decided)
    assert chosen == []
    assert [(r["dv_time"], why) for r, why, _ in left] == [
        ("00:00:01.000", "no fill: 5 frames: a fill mends up to 3"),
        ("00:00:03.000", "no fill: a freeze with no one field damaged"),
        ("00:00:05.000", "no fill: its rows or frames cannot be read")]


def make_dv(path):
    """Two seconds of a test picture with a bright line on row 200 alone,
    an even line, in frame 30 alone: a dropout on one field of one frame."""
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001",
                    "-t", "2", "-vf", "drawbox=x=0:y=200:w=720:h=1:color=white@1:t=fill:enable='eq(n,30)'", "-an",
                    "-target", "ntsc-dv", "-y", str(path)], check=True)


# The build names each finding you decided on that it leaves out -- its
# time, what you decided and why -- in the terminal, left_out.tsv, REPORT.md
# and, decided repair, the repair plan; rows marked by hand on its frame
# cover it, and a tape with nothing previewed is said to be one the page
# cannot open. One decided repair in the overscan is previewed, not left
# out. Only frames that could not be read stop the findings summary waiting
# for verdicts.
@pytest.mark.skipif(not shutil.which("ffmpeg"), reason="ffmpeg makes the capture")
def test_findings_decided_but_left_out_are_named(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    import apply_repairs as A
    dv = tmp_path / "hi8_t.dv"
    make_dv(dv)
    findings = tmp_path / "findings"
    (findings / "hi8_t").mkdir(parents=True)
    (findings / "hi8_t" / "events.json").write_text(json.dumps({"input": str(dv), "events": []}))

    def row(t, frame, rows, frames="1"):
        return {"tape": "hi8_t", "dv_time": t, "dv_frame": str(frame), "type": "line", "rows": rows,
                "field": "even", "frames": frames, "action": "repair", "verdict": "on DVD", "shown_frame": "",
                "donor": ""}
    rows = [row("00:00:00.334", 10, "100-101", frames="5"), row("00:00:01.001", 30, "200-203"),
            row("00:00:01.502", 45, "0-3"), row("00:00:01.668", 50, "470-471"), row("00:00:01.835", 55, "0-1")]
    decided = {P.bf.item_key(rows[0]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[1]): P.bf.Decision(("repair",), ""),
               P.bf.item_key(rows[2]): P.bf.Decision(("recapture",), ""),
               P.bf.item_key(rows[4]): P.bf.Decision(("repair",), "")}
    monkeypatch.setattr(P.bf, "listed_rows", lambda root: rows)
    monkeypatch.setattr(P.bf, "shared_decisions", lambda root: decided)
    d = tmp_path / P.bf.REPAIR_PREVIEWS
    said = []
    assert P.build(str(findings), str(d), log=said.append) == 0
    named = ["t  00:00:00.334  line rows 100-101, decided repair: no fill: 5 frames: a fill mends up to 3",
             "t  00:00:01.502  line rows 0-3, decided recapture: overscan at the top"]
    at = said.index("Not previewed, though you decided on them (2):")
    assert said[at + 1:at + 4] == [f"   {x}" for x in named] + [f"   {P.LEFT_HAND_STEPS}"]
    done = next(x for x in said if x.startswith("Done: 2 finding(s)"))
    assert f"left out: 1 no fill, 1 overscan at the top, 1 overscan at the bottom, each in {d}" in done
    assert [(e["time"], e["why"], e["decided"], e["note"]) for e in P.read_left_out(str(d))] == [
        ("00:00:00.334", "no fill: 5 frames: a fill mends up to 3", "repair", ""),
        ("00:00:01.502", "overscan at the top", "recapture", ""),
        ("00:00:01.668", "overscan at the bottom", "", "")]
    assert [i["time"] for i in json.loads((d / "items.json").read_text())] == ["00:00:01.001", "00:00:01.835"]
    assert P.bf.previews_left_out(str(findings), rows) == set()
    report = P.report(str(d))
    assert "## Not previewed, though decided on (2)\n\n" + "".join(f"- {x}\n" for x in named) in report
    assert P.LEFT_HAND_STEPS in report and "could not be read" not in report
    monkeypatch.setattr(A, "plan_tapes", lambda *args, **kw: {})
    planned = []
    A.plan_command(str(findings), str(d), ["hi8_t"], planned.append)
    at = planned.index("\nDecided repair, but not previewed, so not in this plan (1):")
    assert planned[at + 1:at + 3] == [f"   {named[0]}", f"   {P.LEFT_HAND_STEPS}"]
    planned.clear()
    A.plan_command(str(findings), str(d), ["hi8_other"], planned.append)
    assert not any("not in this plan" in x for x in planned)
    # Rows marked by hand on its frame are previewed on their own, and cover it.
    P.write_hand_rows(str(d), P.manual_key("hi8_t", 45), "hi8_t", 45, [0, 12])
    said.clear()
    assert P.build(str(findings), str(d), log=said.append) == 0
    assert f"   {named[1]} -- {P.LEFT_COVERED}" in said
    # With nothing of the tape previewed, the page has no capture to open.
    rows[:] = rows[2:3]
    (d / P.HAND_ROWS).unlink()
    said.clear()
    assert P.build(str(findings), str(d), log=said.append) == 0
    assert "   [WARN] Nothing of t is previewed, so the page cannot open its capture to mark it." in said


# The whole round: build draws each finding beside its fill and writes
# items.json; a verdict given on the page is kept; the report counts it,
# and how many moments decided recapture a repair would do for.
@pytest.mark.skipif(not shutil.which("ffmpeg"), reason="ffmpeg makes the capture")
def test_build_review_and_report(tmp_path, monkeypatch):
    pytest.importorskip("PIL")
    import numpy as np
    from PIL import Image
    dv = tmp_path / "hi8_t.dv"
    make_dv(dv)
    (tmp_path / "hi8_t.dv-repair_20260916_085500").mkdir()
    (tmp_path / "hi8_t.dv-repair_20260916_085500" / "repair_record.json").write_text(json.dumps({
        "original_start_frame": 30, "original_end_frame": 30, "repaired_at": "2026-09-16T16:08:50+00:00",
        "output": str(tmp_path / "hi8_t_repaired.dv")}))
    findings = tmp_path / "findings"
    (findings / "hi8_t").mkdir(parents=True)
    (findings / "hi8_t" / "events.json").write_text(json.dumps({"input": str(dv), "events": []}))
    rows = [{"tape": "hi8_t", "dv_time": "00:00:01.001", "dv_frame": "30", "type": "line", "rows": "200-203",
             "field": "even", "frames": "1", "action": "recapture", "verdict": "DV only", "shown_frame": "30",
             "donor": ""},
            {"tape": "hi8_t", "dv_time": "00:00:01.502", "dv_frame": "45", "type": "line", "rows": "100-101",
             "field": "odd", "frames": "2", "action": "repair", "verdict": "on DVD", "shown_frame": "46",
             "donor": ""},
            {"tape": "hi8_t", "dv_time": "00:00:30.030", "dv_frame": "900", "type": "line", "rows": "300-301",
             "field": "even", "frames": "1", "action": "repair", "verdict": "on DVD", "shown_frame": "",
             "donor": ""}]                                       # beyond the capture's end: no frame to read
    decided = {P.bf.item_key(rows[0]): P.bf.Decision(("recapture", "repair"), ""),
               P.bf.item_key(rows[1]): P.bf.Decision(("repair",), "")}
    monkeypatch.setattr(P.bf, "listed_rows", lambda root: rows)
    monkeypatch.setattr(P.bf, "shared_decisions", lambda root: decided)
    d = tmp_path / "previews"
    (d / "stills" / "hi8_t").mkdir(parents=True)
    (d / "stills" / "hi8_t" / "gone_pair.jpg").write_bytes(b"from a build before")
    (d / "stills" / "hi8_old").mkdir()
    (d / "stills" / "hi8_old" / "x_pair.jpg").write_bytes(b"a tape with nothing to preview now")
    said = []
    assert P.build(str(findings), str(d), log=said.append) == 0
    # A finding whose frame cannot be read is left out, and said to be --
    # never drawn on a stand-in picture.
    assert any(x.startswith("[WARN] hi8_t 00:00:30.030: left out -- frame(s) 900") for x in said)
    assert any(x.startswith("Done: 2 finding(s) a fill could mend") and "1 frames could not be read" in x
               for x in said)
    assert not (d / "stills" / "hi8_t" / "00-00-30.030_line_300-301_pair.jpg").exists()
    (left,) = P.read_left_out(str(d))
    assert {k: left[k] for k in ("key", "tape", "time", "frame", "frames", "dv", "why")} == {
        "key": P.bf.item_key(rows[2]), "tape": "hi8_t", "time": "00:00:30.030", "frame": "900", "frames": "1",
        "dv": str(dv), "why": "frames could not be read"}
    assert left["dv_id"] == P.bf.capture_identity(str(dv))
    assert not (d / "stills" / "hi8_old").exists()                      # a tape with no previews left
    assert any(x.startswith("Next: look at the 3 not yet reviewed on the page") for x in said)
    items = json.loads((d / "items.json").read_text())
    # Each frame a finding would repair is an item of its own: a finding of
    # one frame keeps its key, the frames of one of two are keyed apart.
    k0, k1 = (P.bf.item_key(r) for r in rows[:2])
    assert [i["key"] for i in items] == [k0, f"{k1} f45", f"{k1} f46"]
    assert [i["finding"] for i in items] == [k0, k1, k1] and [i["part"] for i in items] == [[1, 1], [1, 2], [2, 2]]
    assert [i["shown"] for i in items[1:]] == [45, 46] and items[1]["pair"] != items[2]["pair"]
    assert all((d / "stills" / "hi8_t" / i["pair"]).exists() for i in items)
    assert not (d / "stills" / "hi8_t" / "gone_pair.jpg").exists()
    # The pair: the frame as captured, then repaired from the neighbouring
    # frames, then from the other field -- each the same as captured but on
    # the filled rows, the line gone.
    pair = np.asarray(Image.open(d / "stills" / "hi8_t" / items[0]["pair"]).convert("RGB")).astype(int)
    side = P.MARK_MARGIN + P.cu.W + P.MARK_MARGIN
    panel = lambda j: pair[P.cu.LABEL_BAND:, j * (side + P.cu.PAIR_GAP) + P.MARK_MARGIN:
                           j * (side + P.cu.PAIR_GAP) + P.MARK_MARGIN + P.cu.W]
    captured, from_frames, from_field = panel(0), panel(1), panel(2)
    # The filled rows are marked beside each frame, the mark never too short
    # to see -- red, the other field's damage within it yellow.
    mark = pair[P.cu.LABEL_BAND:, P.MARK_MARGIN // 2]
    red = np.flatnonzero((mark[:, 0] > 200) & (mark[:, 1] < 80) & (mark[:, 2] < 80))
    assert red.max() - red.min() + 1 >= P.MARK_MIN_ROWS and red.min() <= 200 <= red.max()
    fa, fb = items[0]["fill"]
    assert items[0]["neighbours"] == [29, 31] and [len(s) for s in items[0]["shifts_by_frame"]] == [2]
    assert len(items[1]["shifts_by_frame"]) == len(items[1]["both_by_frame"]) == 2      # one each per frame
    for repaired in (from_frames, from_field):
        differs = np.abs(captured - repaired).mean(axis=(1, 2)) > 4
        assert set(np.flatnonzero(differs)) <= set(range(fa - 2, fb + 3)) and differs[200]
        assert captured[200].mean() > repaired[200].mean() + 40         # the bright line filled in
    # The magnified view holds every damaged frame, as captured and repaired
    # both ways.
    zoomed = Image.open(d / "stills" / "hi8_t" / items[1]["zoomed"])
    fa, fb = items[1]["fill"]
    assert fa <= 100 - P.FILL_MARGIN and fb >= 101 + P.FILL_MARGIN
    digest = P.bf.capture_digest(str(dv))
    assert items[1]["capture"] == digest and len(digest) == 12
    assert items[1]["fill_id"] == f"{P.FILL_VERSION} odd {fa}-{fb} capture {digest}" and items[1]["neighbours"] == [44, 47]
    lo, hi = fa - P.CONTEXT, fb + 1 + P.CONTEXT
    assert zoomed.size[1] == 2 * 3 * (P.cu.LABEL_BAND + (hi - lo) * P.MAGNIFY)
    server = P.serve(str(d))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        def post(body):
            req = urllib.request.Request(base + "/api/review", json.dumps(body).encode(),
                                         {"Content-Type": "application/json"})
            return urllib.request.urlopen(req).status
        assert post({"key": items[0]["key"], "verdict": "field", "note": "clean  after the fill"}) == 200
        assert post({"key": items[1]["key"], "verdict": "needs", "note": ""}) == 200
        with pytest.raises(urllib.error.HTTPError):
            post({"key": items[1]["key"], "verdict": "maybe", "note": ""})
        body = urllib.request.urlopen(base + "/api/items").read()
        got = {i["key"]: (i["verdict"], i["note"]) for i in json.loads(body)}
        assert got == {items[0]["key"]: ("field", "clean after the fill"), items[1]["key"]: ("needs", ""),
                       items[2]["key"]: ("", "")}
        # The page is told file names, never where on the machine they are.
        assert items[0]["repaired"]["output"] == str(tmp_path / "hi8_t_repaired.dv")
        assert json.loads(body)[0]["repaired"]["output"] == "hi8_t_repaired.dv" and str(tmp_path).encode() not in body
        assert P.read_reviews(str(d))[items[1]["key"]]["fill"] == items[1]["fill_id"]
        # Asking for a finding to be measured from its detected rows is kept
        # apart from the verdicts, by finding, and shown on every frame of it.
        def ask(key, on):
            req = urllib.request.Request(base + "/api/measure", json.dumps({"key": key, "on": on}).encode(),
                                         {"Content-Type": "application/json"})
            return urllib.request.urlopen(req).status
        assert ask(items[1]["key"], True) == ask(items[0]["key"], True) == 200
        assert set(P.read_requests(str(d))) == {k0, k1}
        assert [i["asked"] for i in json.loads(urllib.request.urlopen(base + "/api/items").read())] == [True] * 3
        assert ask(items[1]["key"], False) == 200 and set(P.read_requests(str(d))) == {k0}
        # Rows marked on a frame are kept by finding and frame, shown on that
        # frame alone, and cleared from it.
        def mark(key, body):
            req = urllib.request.Request(base + "/api/rows", json.dumps(dict(body, key=key)).encode(),
                                         {"Content-Type": "application/json"})
            return json.loads(urllib.request.urlopen(req).read())
        assert mark(items[2]["key"], {"rows": [320, 300]})["rows"] == [[300, 320]]         # dragged upwards
        got = {i["key"]: i["hand"] for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}
        assert got == {items[0]["key"]: [], items[1]["key"]: [], items[2]["key"]: [[300, 320]]}
        assert P.read_hand_rows(str(d)) == {k1: {46: [[300, 320]]}}
        with pytest.raises(urllib.error.HTTPError):
            mark(items[2]["key"], {"rows": [300, 999]})
        assert mark(items[2]["key"], {"clear": True})["rows"] == [] and P.read_hand_rows(str(d)) == {}
        # Rows marked on a frame with no entry -- one a build kept apart --
        # are shown on every entry of their finding, and cleared from there;
        # rows are marked on the frame shown alone.
        P.write_hand_rows(str(d), k1, "hi8_t", 50, [10, 20])
        got = {i["key"]: i["hand_elsewhere"] for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}
        assert got == {items[0]["key"]: {}, items[1]["key"]: {"50": [[10, 20]]}, items[2]["key"]: {"50": [[10, 20]]}}
        for wrong in ({"frame": 50, "rows": [1, 2]}, {"frame": 51, "clear": True}):
            with pytest.raises(urllib.error.HTTPError):
                mark(items[1]["key"], wrong)
        assert mark(items[1]["key"], {"frame": 50, "clear": True}) == {"saved": items[1]["key"], "frame": 50, "rows": [],
                                                                       "field": ""}
        assert P.read_hand_rows(str(d)) == {}
        # A verdict is on the fill it was given on: drawn with another, the
        # preview is not yet reviewed.
        changed = json.loads((d / "items.json").read_text())
        changed[1]["fill_id"] = "odd 90-111"
        (d / "items.json").write_text(json.dumps(changed))
        got = {i["key"]: i["verdict"] for i in json.loads(urllib.request.urlopen(base + "/api/items").read())}
        assert got == {items[0]["key"]: "field", items[1]["key"]: "", items[2]["key"]: ""}
        (d / "items.json").write_text(json.dumps(items))
        assert urllib.request.urlopen(base + f"/stills/hi8_t/{items[1]['zoomed']}").headers["Content-Type"] == "image/png"
        with pytest.raises(urllib.error.HTTPError):
            urllib.request.urlopen(base + "/stills/../items.json")
    finally:
        server.shutdown()
        server.server_close()
    text = P.report(str(d))
    # One frame of the second finding needs a recapture, the other has no
    # verdict yet: listed as needing one, counted not reviewed.
    assert "| **all** | 2 | 0 | 1 | 0 | 0 | 0 | 0 | 1 | 1 |" in text   # one decided recapture a repair would do for
    assert "## Needing a recapture or splice (1)" in text
    assert "- t  00:00:01.502  line rows 100-101 -- decided repair (not every frame reviewed yet)" in text
    assert "## Left out: frames that could not be read (1)" in text and "- t  00:00:30.030" in text
    assert "## Repaired before (1)" in text and "- t  00:00:01.001 -- 2026-09-16, in hi8_t_repaired.dv" in text
    # The capture replaced: built again, each preview is of another file's
    # pictures, and a verdict given on the old one's is not on it.
    os.utime(dv, (1, 1))
    assert P.build(str(findings), str(d), log=said.append) == 0
    again = json.loads((d / "items.json").read_text())
    assert again[0]["capture"] != digest and again[0]["fill_id"] != items[0]["fill_id"]
    # Built again, the finding asked for is measured from its detected rows.
    assert again[0]["grown"] and again[0]["measured"] and " grown " in again[0]["fill_id"]
    assert not again[1].get("grown")
    assert [P.verdict_on(P.read_reviews(str(d)), i) for i in again] == ["", "", ""]


PAGE_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const els = {}, posted = [], keys = [];
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, blur() { this.blurred = true; }, innerHTML: '',
    getAttribute(n) { return this[n]; }, offsetLeft: 0, offsetTop: 0, offsetWidth: 0, offsetHeight: 0});
}
const buttons = ['frames', 'field', 'needs', 'unsure', 'nothing'].map(v => {
  const b = {dataset: {v}}; b.classList = {toggle(c, on) { b.on = !!on; }}; return b; });
const lit = () => buttons.filter(b => b.on).map(b => b.dataset.v);
const mouse = {mousemove: [], mouseup: []};
global.document = {getElementById: el, addEventListener(type, f) { if (type === 'keydown') keys.push(f);
    else if (mouse[type]) mouse[type].push(f); },
  querySelectorAll: sel => sel === '[data-v]' ? buttons : []};
global.localStorage = {getItem: () => null, setItem() {}};
global.window = {addEventListener() {}};
const item = (k, decided) => ({key: k, tape: 't1', short: 't1', time: '00:00:01.000', type: 'line', rows: [10, 11],
  field: 'even', frames: 1, decided, proposed: 'repair', dvd: 'on DVD', donor: '', whole: false,
  fill: [6, 15], both: [], fill_id: 'even 6-15',
  pair: k + '_pair.jpg', zoomed: k + '_rows.png', verdict: '', note: ''});
const items = [Object.assign(item('k1', 'repair'), {frames: 2, frame: 10, shown: 10, part: [1, 2], neighbours: [9, 12],
                 hand: [[5, 9]], hand_by_frame: [[], []], hand_elsewhere: {63: [[100, 120]]},
                 hand_unfilled: {10: 'nothing to fill it from', 63: 'it is too far'},
                 both: [[13, 15]], both_by_frame: [[], [[13, 15]]],
                 shifts_by_frame: [[[1.5, 2, -3], [1.2, -2, 4]], [[9.9, 8, 8], [9.9, 8, 8]]]}),
               Object.assign(item('k2', 'recapture,repair'), {marked: true}),
               Object.assign(item('k3', 'repair'), {type: 'spike', rows: [0, 479], measured: true, found: true,
                 frame: 21, frames: 1, shown: 21, run: [20, 3], neighbours: [19, 23], clean: [true, false],
                 fill: [0, 479], fill_by_frame: [[[0, 479]], [[100, 140]], []], both_by_frame: [[], [[100, 140]], []],
                 both: [[100, 140]], shifts_by_frame: [[], [[2.5, 1, 2], [3.5, -2, -4]], []]})];
const marks = {};
const merge = rs => rs.slice().sort((a, b) => a[0] - b[0]).reduce((o, r) => {
  const l = o[o.length - 1]; if (l && r[0] <= l[1] + 1) l[1] = Math.max(l[1], r[1]); else o.push(r.slice()); return o; }, []);
global.fetch = (url, opts) => {
  if (url === '/api/items') return Promise.resolve({ok: true, json: () => Promise.resolve(items)});
  const body = JSON.parse(opts.body); posted.push(body);
  if (url === '/api/rows') {                       // kept as the server keeps them: by frame, merged
    const at = body.key + ' ' + (body.frame === undefined ? 'shown' : body.frame);
    marks[at] = body.clear ? [] : merge((marks[at] || []).concat([body.rows]));
    return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key, rows: marks[at]})});
  }
  return Promise.resolve({ok: true, json: () => Promise.resolve({saved: 'x'})});
};
el('filter').value = 'all';
eval(script);
const wait = () => new Promise(r => setTimeout(r, 20));
const press = (key, target, more) => { for (const f of keys) f(Object.assign({key, target: target || {tagName: 'BODY'},
  preventDefault() {}}, more)); };
setTimeout(async () => {
  const out = {start: els.pos.textContent, lit: lit(), src: els.img.src, what: els.what.textContent,
               title: els.title.textContent, apart: els.apart.innerHTML};
  press('ArrowRight'); await wait(); out.stepped = [els.pos.textContent, posted.length];   // nothing recorded
  press('2'); await wait(); out.given = posted.map(p => [p.key, p.verdict]); out.markedWhat = els.what.textContent;
  press('5'); await wait(); out.nothing = posted.map(p => [p.key, p.verdict]).slice(-1)[0];
  press('u'); await wait(); out.open = els.pos.textContent;                              // the next not reviewed
  els.note.value = 'typed, not yet saved'; els.note.oninput(); press('m'); await wait();
  out.asked = posted[posted.length - 1]; out.askedStatus = els.status.textContent;
  out.noteKept = [els.note.value, posted[posted.length - 2]];
  out.measured = [els.title.textContent, els.what.textContent];
  press('1', null, {ctrlKey: true}); await wait(); out.shortcut = posted.length;          // the browser's
  Object.assign(els.img, {naturalHeight: 510, offsetHeight: 510, offsetWidth: 2312,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 510, width: 2312})});
  els.img.onmousedown({clientY: 230, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 251});
  out.overlay = els.marks.innerHTML;
  for (const f of mouse.mouseup) f({clientY: 251}); await wait();
  out.handRows = posted[posted.length - 1]; out.handWhat = els.what.textContent; out.handStatus = els.status.textContent;
  out.pending = els.marks.innerHTML;
  items[2].hand_by_frame = [[], [[200, 221]], []];                       // a build has filled them
  press('ArrowLeft'); await wait(); press('ArrowRight'); await wait();
  out.filled = [els.marks.innerHTML, els.what.textContent.includes('200-221 -- filled in both fields (cyan)')];
  const drag = async (y0, y1) => { els.img.onmousedown({clientY: y0, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: y1}); for (const f of mouse.mouseup) f({clientY: y1}); await wait(); };
  await drag(330, 341);                                                       // rows 300-311, apart from the filled
  out.added = [els.marks.innerHTML, els.what.textContent];
  await drag(240, 260);                                                       // rows 210-230, over the filled
  out.overlapped = [els.marks.innerHTML, els.what.textContent];
  press('x'); await wait(); out.cleared = [posted[posted.length - 1], els.what.textContent.includes('marked on this frame')];
  press('s'); await wait(); out.zoomedSrc = els.img.src;
  press('Home'); await wait(); els.apart.onclick({target: {dataset: {frame: '63'}}}); await wait();
  out.apartCleared = [posted[posted.length - 1], els.apart.innerHTML];
  els.filter.value = 'other'; await els.filter.onchange(); await wait(); out.other = els.pos.textContent;
  console.log(JSON.stringify(out));
}, 20);
"""


# Keys 1-3 give the verdict; stepping past a finding records nothing; u goes
# to the next one not reviewed; a key with Ctrl is the browser's; s shows the
# rows magnified; a filter keeps the findings decided recapture or splice.
# An event of several frames is described by the frame shown: its shifts,
# and each run of the other field's damage with its frame.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_the_page_keys(tmp_path):
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(PAGE_HARNESS)
    r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["start"] == "1 / 3" and out["lit"] == [] and out["src"] == "/stills/t1/k1_pair.jpg"
    assert out["title"].endswith("--  frame 1 of 2 to repair: f10")
    assert "lined up with f10: f9 shifted 2 rows, -3 columns (left 1.5 apart); f12 shifted -2 rows, 4 columns" in out["what"]
    assert "8 rows" not in out["what"] and "the odd field is damaged too on f11 rows 13-15 (yellow)" in out["what"]
    assert "rows you marked on this frame: 5-9 -- not filled: nothing to fill it from" in out["what"]
    title, what = out["measured"]
    assert title == "t1  00:00:01.000  (spike, the field measured: even, 3 frames)"
    assert "measured on the capture: frames f20-f22 damaged (the finding: f21); no clean frame found near f23, " \
           "which stands in" in what
    assert "filled: even lines f20 0-479; f21 100-140; f22 none; the odd field is damaged too on f21 rows 100-140" in what
    assert "from the clean frames, lined up with f21: f19 shifted 1 rows, 2 columns (left 2.5 apart)" in what
    assert out["stepped"] == ["2 / 3", 0]
    assert out["given"] == [["k2", "field"]] and out["markedWhat"].startswith("marked by you in glitches.tsv\n")
    assert out["nothing"] == ["k2", "nothing"]                          # 5: nothing to repair here
    assert out["open"] == "3 / 3" and out["shortcut"] == 4               # 5, the note, m; Ctrl+1 did nothing
    assert out["asked"] == {"key": "k3", "on": True} and out["askedStatus"].startswith("measuring asked for")
    assert out["noteKept"] == ["typed, not yet saved", {"key": "k3", "verdict": "", "note": "typed, not yet saved"}]
    # Rows dragged over on the picture are drawn over it as they are dragged,
    # marked on the frame shown, and cleared with x.
    assert "top:230px" in out["overlay"] and "height:22px" in out["overlay"]
    assert out["handRows"] == {"key": "k3", "rows": [200, 221]}
    assert "rows you marked on this frame: 200-221 -- the next build fills both fields there" in out["handWhat"]
    assert out["handStatus"] == ("rows 200-221 marked on f21: the next build fills them in both fields, unless you "
                                 "say which field they are damaged in -- explore neighbouring frames, then the "
                                 "buttons there")
    assert "top:230px" in out["pending"]                                  # waiting for a build: over the picture
    assert out["filled"] == ["", True]                                     # filled: the picture left clear
    # Rows marked after a build: only those not yet filled are drawn over the
    # picture, and the line says which are filled and which wait.
    overlay, what = out["added"]
    assert "top:330px" in overlay and "height:12px" in overlay and "top:230px" not in overlay
    assert "200-221 -- filled in both fields (cyan); 300-311 -- the next build fills both fields there" in what
    overlay, what = out["overlapped"]
    assert "top:252px" in overlay and "height:9px" in overlay and "top:330px" in overlay and "top:230px" not in overlay
    assert "200-221 -- filled in both fields (cyan); 222-230, 300-311 -- the next build fills both fields there" in what
    assert out["cleared"] == [{"key": "k3", "clear": True, "frame": 21}, False]
    # Rows marked on a frame of the finding with no entry are listed, with
    # why they were not filled, and cleared from there.
    assert "rows you marked on f63: 100-120 -- not filled: it is too far" in out["apart"]
    assert 'data-frame="63"' in out["apart"]
    assert out["apartCleared"] == [{"key": "k1", "clear": True, "frame": 63}, ""]
    assert out["zoomedSrc"] == "/stills/t1/k3_rows.png"
    assert out["other"] == "1 / 1"


OPENING_HARNESS = r"""
const script = require('fs').readFileSync(process.argv[2], 'utf8');
const [saved, verdicts] = [JSON.parse(process.argv[3]), JSON.parse(process.argv[4])];
const els = {};
function el(id) {
  return els[id] || (els[id] = {id, value: '', textContent: '', className: '', dataset: {}, style: {}, hidden: false,
    classList: {toggle() {}}, removeAttribute() {}, focus() {}, innerHTML: '', getAttribute(n) { return this[n]; }});
}
global.document = {getElementById: el, addEventListener() {}, querySelectorAll: () => []};
global.localStorage = {getItem: () => JSON.stringify(saved), setItem() {}};
global.window = {addEventListener() {}};
const items = [['k1', 't1'], ['k2', 't1'], ['k3', 't2'], ['k4', 't2']].map(([key, tape], n) => ({key, tape,
  short: tape, time: `00:00:0${n}.000`, type: 'line', rows: [10, 11], field: 'even', frame: n, frames: 1, shown: n,
  decided: 'repair', proposed: 'repair', dvd: 'on DVD', donor: '', whole: false, fill: [6, 15], both: [],
  fill_id: 'even 6-15', pair: key + '_pair.jpg', zoomed: key + '_rows.png', verdict: verdicts[n], note: ''}));
global.fetch = () => Promise.resolve({ok: true, json: () => Promise.resolve(items)});
eval(script);
setTimeout(() => console.log(JSON.stringify({pos: els.pos.textContent, tape: els.tape.value,
  filter: els.filter.value, src: els.img.src})), 20);
"""


# The page opens on what waits for a verdict, every tape's, from the first --
# not on the tape, filter and finding it was left at; with nothing waiting
# it opens where it was left.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_the_page_opens_on_what_waits_for_a_verdict(tmp_path):
    (tmp_path / "page.js").write_text(re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1))
    (tmp_path / "harness.js").write_text(OPENING_HARNESS)
    left = {"tape": "t2", "filter": "all", "key": "k4"}

    def opened(verdicts):
        r = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js"), json.dumps(left),
                            json.dumps(verdicts)], capture_output=True, text=True, timeout=30)
        assert r.returncode == 0, r.stderr
        return json.loads(r.stdout.strip().splitlines()[-1])
    assert opened(["frames", "", "field", ""]) == {"pos": "1 / 2", "tape": "", "filter": "open",
                                                   "src": "/stills/t1/k2_pair.jpg"}
    assert opened(["frames", "field", "needs", "nothing"]) == {"pos": "2 / 2", "tape": "t2", "filter": "all",
                                                               "src": "/stills/t2/k4_pair.jpg"}


@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_explore_frames_marks_only_the_picture_that_finished_loading(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, pending = [];
global.fetch = (url, opts) => {
  if (!url.startsWith('/api/context?')) return ordinaryFetch(url, opts);
  const frame = +new URL('http://localhost' + url).searchParams.get('frame');
  return new Promise(resolve => pending.push(() => resolve({ok: true, json: () => Promise.resolve({
    frame, total: 100, time: 'time-' + frame, capture: 'capture-id', rows: [], image: 'picture-' + frame})})));
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  const dragRows = async () => {
    els.img.onmousedown({clientY: 200, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: 220});
    for (const f of mouse.mouseup) f({clientY: 220}); await wait();
  };
  press('e'); await wait();
  out.entered = !els.contextControls.hidden && buttons.every(b => b.disabled);
  await dragRows(); out.beforeImage = posted.length;
  pending.shift()(); await wait();
  await dragRows(); out.beforeLoad = posted.length;
  els.img.onload();
  await dragRows(); out.marked = posted[posted.length - 1]; out.overlay = els.marks.innerHTML;
  press('1'); await wait(); out.noVerdict = posted.length;
  press(']'); await wait(); pending.shift()(); await wait(); els.img.onload();
  await dragRows(); out.nextFrame = posted[posted.length - 1];
  press('x'); await wait(); out.clear = posted[posted.length - 1];
  // The second decode finishes first. The older response must never relabel the displayed frame.
  press(']'); await wait(); press(']'); await wait();
  pending.pop()(); await wait(); els.img.onload();
  out.newest = [els.title.textContent, els.img.src];
  pending.shift()(); await wait(); out.afterOldResponse = [els.title.textContent, els.img.src];
  await dragRows(); out.afterRace = posted[posted.length - 1];
  press('Escape'); await wait();
  out.returned = [els.contextControls.hidden, els.img.src, buttons.every(b => !b.disabled)];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["entered"] and out["beforeImage"] == out["beforeLoad"] == 0
    assert out["marked"] == {"key": "k1", "context": True, "frame": 10, "capture": "capture-id", "rows": [200, 220]}
    assert "top:200px" in out["overlay"] and "height:21px" in out["overlay"]
    assert out["noVerdict"] == 1 and out["nextFrame"]["frame"] == 11
    assert out["clear"] == {"key": "k1", "context": True, "frame": 11, "capture": "capture-id", "clear": True}
    assert out["newest"] == out["afterOldResponse"] and out["afterRace"]["frame"] == 13
    assert out["returned"] == [True, "/stills/t1/k1_pair.jpg", True]


# A typed time names the frame on the screen then. Every time the page shows
# -- a frame's start, rounded to the millisecond -- names that frame, the
# starts on a half millisecond too (frame 15 starts at 0.5005 s).
def test_a_typed_time_names_the_frame_on_the_screen_then():
    frames = 66833
    for n in list(range(0, frames, 997)) + [15, 45, 34017, 36046, frames - 1]:
        assert P.frame_at(P.bf.hms(n / P.cu.FPS), frames) == n
    assert P.frame_at("18:55.034", frames) == P.frame_at(" 0:18:55.034 ", frames) == 34017
    assert P.frame_at("1135.034", frames) == 34017
    assert P.frame_at(P.bf.hms(34017 / P.cu.FPS + 0.03), frames) == 34017      # still on the screen
    for typed in ("0:40:00", "inf:00"):
        with pytest.raises(ValueError, match=rf"^{typed} is past the end of this capture, 00:37:09\.961$"):
            P.frame_at(typed, frames)
    for typed in ("18;55", "18:5x", "-1:00"):
        with pytest.raises(ValueError, match=f"^{typed} is not a time: type it as 0:18:55.034 or 18:55$"):
            P.frame_at(typed, frames)


# The server answers a time with the frame on the screen then, and refuses
# one past the end with where the capture ends.
def test_explore_goes_to_a_typed_time(tmp_path, monkeypatch):
    import numpy as np
    pytest.importorskip("PIL")
    item = {"key": "finding", "tape": "tape", "dv": "server-owned.dv", "shown": 1}
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [item])
    monkeypatch.setattr(P.cu, "frame_count", lambda dv: 100)
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")
    monkeypatch.setattr(P.cu, "rgb_frames", lambda *args: [np.zeros((P.cu.H, P.cu.W, 3), np.uint8)])
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def at(time):
        return base + "/api/context?" + urllib.parse.urlencode({"key": item["key"], "time": time})
    try:
        with urllib.request.urlopen(at("0:00:02.035"), timeout=5) as response:
            body = json.load(response)
        assert (body["frame"], body["time"]) == (61, "00:00:02.035")
        with pytest.raises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(at("0:00:04"), timeout=5)
        with caught.value as response:
            assert response.code == 400
            assert json.load(response) == {"error": "0:00:04 is past the end of this capture, 00:00:03.303"}
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# Explored, a finding's own frame shows the rows marked on its preview, and
# rows marked there are the finding's, as on its preview -- never a second,
# manual repair of the frame -- as is the field said of them, kept when more
# rows are marked. Rows marked there while exploring before, kept for the
# frame, are shown too and made the finding's at the first change -- alone,
# with the field said of them. Cleared, every row the frame shows goes. Any
# other frame keeps its marks apart, and says how far it is from the
# finding's.
def test_explore_marks_a_findings_own_frame_as_its_preview_does(tmp_path, monkeypatch):
    import numpy as np
    pytest.importorskip("PIL")
    item = {"key": "finding", "tape": "tape", "dv": "server-owned.dv", "shown": 1, "time": "00:00:00.033",
            "field": "even"}
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [dict(item)])
    monkeypatch.setattr(P.cu, "frame_count", lambda dv: 5)
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")
    monkeypatch.setattr(P.cu, "rgb_frames", lambda *args: [np.zeros((P.cu.H, P.cu.W, 3), np.uint8)])
    P.write_hand_rows(str(tmp_path), "finding", "tape", 1, [37, 85])               # marked on its preview
    P.write_hand_rows(str(tmp_path), P.manual_key("tape", 1), "tape", 1, [400, 410])  # explored before
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def context(frame):
        url = base + "/api/context?" + urllib.parse.urlencode({"key": "finding", "frame": frame})
        with urllib.request.urlopen(url, timeout=5) as response:
            return json.load(response)

    def post(body):
        request = urllib.request.Request(base + "/api/rows", json.dumps(
            {"key": "finding", "context": True, "capture": "capture-id", **body}).encode(),
            {"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return json.load(response)
        except urllib.error.HTTPError as caught:
            with caught as response:
                return json.load(response)
    try:
        own = context(1)
        assert (own["rows"], own["owned"], own["owner"], own["apart"]) == (
            [[37, 85], [400, 410]], [[37, 85]], {"finding": "finding", "time": "00:00:00.033", "field": "even"}, 0)
        saved = post({"frame": 1, "rows": [236, 355]})
        every = [[37, 85], [236, 355], [400, 410]]
        assert (saved["rows"], saved["owned"]) == (every, every)
        assert P.read_hand_rows(str(tmp_path)) == {"finding": {1: every}}
        assert post({"frame": 1, "field": "even"})["field"] == "even"
        assert P.read_hand_fields(str(tmp_path)) == {"finding": {1: "even"}} and context(1)["field"] == "even"
        assert post({"frame": 1, "rows": [100, 120]})["field"] == "even"           # kept with rows marked after
        assert post({"frame": 1, "clear": True})["rows"] == []
        assert P.read_hand_rows(str(tmp_path)) == {}
        P.write_hand_rows(str(tmp_path), P.manual_key("tape", 1), "tape", 1, [400, 410])   # explored before, alone
        P.write_hand_field(str(tmp_path), P.manual_key("tape", 1), 1, "odd")
        assert (context(1)["rows"], context(1)["field"]) == ([[400, 410]], "odd")
        assert post({"frame": 1, "field": "even"})["rows"] == [[400, 410]]
        assert P.read_hand_rows(str(tmp_path)) == {"finding": {1: [[400, 410]]}}
        assert P.read_hand_fields(str(tmp_path)) == {"finding": {1: "even"}}
        assert post({"frame": 1, "clear": True})["rows"] == []
        # On the preview: rows marked keep the field said; cleared, it goes
        # with them, and rows marked after have none.
        on_preview = lambda body: post({"context": False, **body})
        post({"frame": 1, "rows": [10, 20]})
        post({"frame": 1, "field": "even"})
        assert on_preview({"rows": [30, 40]})["field"] == "even"
        assert on_preview({"clear": True, "frame": 1})["field"] == ""
        assert on_preview({"rows": [50, 60]})["field"] == ""
        assert on_preview({"clear": True, "frame": 1})["rows"] == []
        other = context(3)
        assert (other["owner"], other["apart"], other["from"]) == (None, 2, "00:00:00.033")
        assert post({"frame": 3, "rows": [10, 20]})["rows"] == [[10, 20]]
        assert P.read_hand_rows(str(tmp_path)) == {P.manual_key("tape", 3): {3: [[10, 20]]}}
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# On the page: explored, the finding's own frame says so, and the field it
# fills; a field said there is the finding's -- its own field one the other
# field can mend, the other one not; rows marked there show on its preview
# on return, with the field said for the next build; the next frame says how
# far it is from the finding's. Cleared on the preview, the field goes with
# the rows: rows marked after are filled in both fields.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_explore_shows_a_findings_own_frame_and_its_marks(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch;
let said = '';                                     // the field the server keeps for f10's rows
global.fetch = (url, opts) => {
  if (url === '/api/rows' && !JSON.parse(opts.body).context) {
    if (JSON.parse(opts.body).clear) said = '';
    return ordinaryFetch(url, opts).then(r => r.json())
      .then(out => ({ok: true, json: () => Promise.resolve({...out, field: said})}));
  }
  if (url === '/api/rows' && 'field' in JSON.parse(opts.body)) said = JSON.parse(opts.body).field;
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame'), own = frame === 10;
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 'time-' + frame,
      capture: 'capture-id', rows: own ? [[5, 9]] : [], owned: own ? [[5, 9]] : [], field: '',
      owner: own ? {finding: 'k1', time: '00:00:01.000', field: 'even'} : null, apart: frame - 10, from: 'time-10',
      image: 'picture-' + frame})});
  }
  if (url === '/api/rows' && JSON.parse(opts.body).context) {
    const body = JSON.parse(opts.body); posted.push(body);
    if ('field' in body) return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key,
      frame: body.frame, rows: [[5, 9]], owned: [[5, 9]], field: body.field})});
    return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key, frame: body.frame,
      rows: [[5, 9], body.rows], owned: [[5, 9], body.rows], field: 'odd'})});
  }
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  press('e'); await wait(); els.img.onload();
  out.own = [els.title.textContent, els.what.textContent, els.fieldButtons.hidden];
  press('f'); await wait(); out.even = [posted[posted.length - 1], els.status.textContent];
  press('f'); await wait(); out.odd = [posted[posted.length - 1].field, els.status.textContent];
  els.img.onmousedown({clientY: 200, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 220}); for (const f of mouse.mouseup) f({clientY: 220}); await wait();
  out.marked = [posted[posted.length - 1], els.status.textContent];
  els.fieldButtons.onclick({target: {dataset: {field: 'even'}}}); await wait();
  delete items[0].hand_unfilled;                   // the page's own item: its rows not kept apart
  press(']'); await wait(); els.img.onload();
  out.next = [els.title.textContent, els.fieldButtons.hidden];
  press('Escape'); await wait();
  out.preview = els.what.textContent;
  press('x'); await wait(); out.cleared = els.what.textContent;
  els.img.onmousedown({clientY: 200, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 220}); for (const f of mouse.mouseup) f({clientY: 220}); await wait();
  out.remarked = els.what.textContent;
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert "rows you marked on this frame" not in out["cleared"]
    assert "-- the next build fills both fields there" in out["remarked"] and "even lines there" not in out["remarked"]
    assert out["own"] == ["t1  time-10  capture frame 10 / 99 -- the finding's own frame",
                          "Original capture: the frame of the finding at 00:00:01.000. Rows you mark here are that "
                          "finding's, as on its preview. It fills the even lines: rows you say are damaged in them "
                          "alone the other field can mend too.", False]
    assert out["even"] == [{"key": "k1", "context": True, "frame": 10, "capture": "capture-id", "field": "even"},
                           "f10: damaged in the even lines -- the next build can repair those lines from the other "
                           "field too"]
    assert out["odd"] == ["odd", "f10: damaged in the odd lines -- but the finding fills the even lines: the next "
                                 "build fills these rows in both fields, from the neighbouring frames alone"]
    assert out["marked"][0] == {"key": "k1", "context": True, "frame": 10, "capture": "capture-id", "rows": [200, 220]}
    assert out["marked"][1].startswith("rows 200-220 marked on f10, the finding's own frame, damaged in the odd lines")
    assert out["next"] == ["t1  time-11  capture frame 11 / 99 -- 1 frame after the finding's (time-10)", False]
    assert "rows you marked on this frame: 5-9, 200-220 -- the next build fills the even lines there" in out["preview"]


# The box beside go takes a time or a whole frame number and shows the time
# of the frame shown; stepping goes on from the frame a time named, and
# anything else is refused without asking the server.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_explore_goes_to_a_typed_time_or_frame(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, asked = [];
global.fetch = (url, opts) => {
  if (!url.startsWith('/api/context?')) return ordinaryFetch(url, opts);
  const q = new URL('http://localhost' + url).searchParams;
  asked.push(q.has('time') ? 'time ' + q.get('time') : 'frame ' + q.get('frame'));
  const frame = q.has('time') ? 34017 : +q.get('frame');
  return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 66833, time: 'time-' + frame,
    capture: 'capture-id', rows: [], field: '', owner: null, owned: [], apart: frame - 10, from: 'time-10',
    image: 'picture-' + frame})});
};
setTimeout(async () => {
  const out = {};
  await els.explore.onclick(); await wait(); els.img.onload();
  out.opened = els.contextFrame.value;
  els.contextFrame.value = ' 0:18:55.034 '; await els.frameGo.onclick(); await wait(); els.img.onload();
  out.timed = [els.contextFrame.value, els.title.textContent];
  press(']'); await wait(); els.img.onload();
  els.contextFrame.value = '36046'; await els.frameGo.onclick(); await wait();
  out.framed = els.contextFrame.value;
  const before = asked.length;
  els.contextFrame.value = '1135.034'; await els.frameGo.onclick(); await wait();
  out.refused = [asked.length - before, els.status.textContent, els.status.className];
  out.asked = asked;
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["opened"] == "time-10"
    assert out["timed"] == ["time-34017",
                            "t1  time-34017  capture frame 34017 / 66832 -- 34007 frames after the finding's (time-10)"]
    assert out["framed"] == "time-36046"
    assert out["refused"] == [0, "type a time, as 0:18:55.034 or 18:55, or a whole frame number", "bad"]
    assert out["asked"] == ["frame 10", "time 0:18:55.034", "frame 34018", "frame 36046"]


def test_adjacent_manual_marks_are_independent_previews_and_never_used_as_clean_donors(tmp_path, monkeypatch):
    frames, rng = moving_scene(down=0, along=0)
    for f in (55, 56):
        frames[f][200:221] = rng.integers(0, 255, size=frames[f][200:221].shape)
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    # There are no detector findings at all. The only candidates are manual marks.
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([], {}))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    for f in (55, 56):
        P.write_hand_rows(str(tmp_path), P.manual_key("t", f), "t", f, [200, 220])
    items, _ = P.prepared("unused", str(tmp_path))
    assert [i["frame"] for i in items] == [55, 56]
    for item in items:
        own = item["frame"]
        P.repaired_frames(item)
        assert item["pair_frames"] == [own] and item["run"] == [own, 1]
        assert not {55, 56}.intersection(item["neighbours"])
        assert item["hand_by_frame"] == [[[200, 220]]]


# Rows marked on a finding's own frame -- on its preview, or explored, both
# kept with the finding -- are damage on your word to the fills near it as
# well: a repair of the next frame never fills from it, though nothing on
# the picture shows the damage. Measured with the explored marks alone, it
# would.
def test_a_findings_marked_frame_is_never_a_clean_donor_for_a_repair_beside_it(tmp_path, monkeypatch):
    frames, rng = moving_scene(down=0, along=0)
    frames[56][200:221] = rng.integers(0, 255, size=frames[56][200:221].shape)      # f55: no damage to be seen
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    finding = {"key": "t  00:00:01.835  line rows 200-201 (1 frame(s))", "tape": "t", "short": "t",
               "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55, "type": "line", "rows": [200, 201],
               "field": "even", "measured": False, "marked": False, "whole": False, "decided": "repair",
               "proposed": "repair", "dvd": "on DVD", "donor": "", "dv": str(dv), "capture": "capture-id",
               "repaired": None, "pair": "f55_pair.jpg", "zoomed": "f55_rows.png"}
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([dict(finding)], []))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    P.write_hand_rows(str(tmp_path), finding["key"], "t", 55, [200, 220])
    P.write_hand_rows(str(tmp_path), P.manual_key("t", 56), "t", 56, [200, 220])
    items, _ = P.prepared("unused", str(tmp_path))
    beside = next(i for i in items if i.get("manual"))
    assert beside["frame"] == 56 and beside["reference_hand"] == {55: [[200, 220]], 56: [[200, 220]]}
    alone = dict(beside, reference_hand={56: [[200, 220]]})
    P.repaired_frames(beside)
    P.repaired_frames(alone)
    assert beside["neighbours"] == [54, 57] and 55 in alone["neighbours"]


# Each field drawn alone keeps its lines on their own rows: the even field's
# line 2k on rows 2k and 2k+1, the odd field's line 2k+1 on rows 2k+1 and
# 2k+2 -- so rows marked on the frame line up with it.
def test_a_field_drawn_alone_keeps_each_line_on_its_row():
    import numpy as np
    picture = np.arange(480)[:, None, None] * np.ones((1, 4, 3), int)
    even, odd = P.field_view(picture, "even"), P.field_view(picture, "odd")
    assert even.shape == odd.shape == picture.shape
    assert [int(even[y, 0, 0]) for y in range(6)] == [0, 0, 2, 2, 4, 4] and int(even[479, 0, 0]) == 478
    assert [int(odd[y, 0, 0]) for y in range(6)] == [1, 1, 1, 3, 3, 5] and int(odd[479, 0, 0]) == 479


# A dropout compensator's fill -- a block of one field's lines, each the
# line above it in that field copied -- names that field on the rows marked;
# the frame as captured names none, and with no rows there is nothing to say.
def test_the_compensators_copied_lines_name_the_torn_field():
    frames, _ = moving_scene(down=0, along=0)
    clean = frames[50]
    for field, parity in (("even", 0), ("odd", 1)):
        torn = clean.copy()
        for y in range(202 + parity, 240, 2):
            torn[y] = torn[y - 2]
        reading = P.copied_lines(torn, [[200, 240]])
        assert reading["torn"] == field and reading[field][0] >= 15 and reading[P.other(field)][0] == 0
    assert P.copied_lines(clean, [[200, 240]]) == {"even": [0, 21], "odd": [0, 20], "torn": ""}
    assert P.copied_lines(clean, []) is None


# Explored, a frame comes with each field drawn alone, and -- where rows are
# marked -- what was measured on them; marking rows measures them again.
def test_explore_shows_each_field_and_measures_the_rows_marked(tmp_path, monkeypatch):
    import base64
    import io
    import numpy as np
    pytest.importorskip("PIL")
    from PIL import Image
    frames, _ = moving_scene(down=0, along=0)
    torn = np.zeros((P.cu.H, P.cu.W, 3), np.uint8)
    torn[:, :frames[50].shape[1]] = frames[50]
    for y in range(202, 240, 2):
        torn[y] = torn[y - 2]
    item = {"key": "finding", "tape": "tape", "dv": "server-owned.dv", "shown": 1, "time": "00:00:00.033",
            "field": "even"}
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [dict(item)])
    monkeypatch.setattr(P.cu, "frame_count", lambda dv: 5)
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")
    monkeypatch.setattr(P.cu, "rgb_frames", lambda *args: [torn.copy()])
    P.write_hand_rows(str(tmp_path), P.manual_key("tape", 3), "tape", 3, [200, 240])
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def context(frame):
        url = base + "/api/context?" + urllib.parse.urlencode({"key": "finding", "frame": frame})
        with urllib.request.urlopen(url, timeout=5) as response:
            return json.load(response)
    picture = lambda uri: np.asarray(Image.open(io.BytesIO(base64.b64decode(uri.split(",", 1)[1]))).convert("RGB"))
    try:
        got = context(3)
        assert got["reading"]["torn"] == "even"
        for field in ("even", "odd"):
            assert np.array_equal(picture(got[field]), P.field_view(torn, field))
        assert context(2)["reading"] is None
        request = urllib.request.Request(base + "/api/rows", json.dumps(
            {"key": "finding", "context": True, "capture": "capture-id", "frame": 2, "rows": [200, 240]}).encode(),
            {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=5) as response:
            assert json.load(response)["reading"]["torn"] == "even"
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# On the page, v shows the whole frame, the even lines alone and the odd
# lines alone in turn, kept while stepping frames; and what was measured is
# said. Rows marked on a field shown alone are the lines drawn where the drag
# starts and ends -- each line is drawn on two rows -- and on the whole frame
# the rows themselves.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_explore_shows_one_field_and_says_what_was_measured(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch;
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 'time-' + frame,
      capture: 'capture-id', rows: [[200, 240]], owned: [], field: '', owner: null, apart: frame - 10, from: 't',
      reading: {even: [19, 21], odd: [0, 20], torn: 'even'},
      image: 'picture-' + frame, even: 'even-' + frame, odd: 'odd-' + frame})});
  }
  if (url === '/api/rows' && JSON.parse(opts.body).context) {
    const body = JSON.parse(opts.body); posted.push(body);
    return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key, frame: body.frame,
      rows: [[200, 240], body.rows], field: '', reading: {even: [1, 30], odd: [1, 30], torn: ''}})});
  }
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {shown: []};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  press('e'); await wait(); els.img.onload();
  out.reading = els.reading.textContent;
  for (let n = 0; n < 3; n++) { press('v'); await wait(); out.shown.push(els.img.src); }
  press('v'); await wait(); els.img.onload();
  press(']'); await wait(); els.img.onload(); out.stepped = els.img.src;
  const drag = async (a, b) => { els.img.onmousedown({clientY: a, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: b}); for (const f of mouse.mouseup) f({clientY: b}); await wait();
    return posted[posted.length - 1].rows; };
  out.even = await drag(201, 221); out.marked = [posted[posted.length - 1], els.reading.textContent];
  press('v'); await wait(); els.img.onload();
  out.odd = [await drag(200, 220), await drag(0, 9)];
  press('v'); await wait(); els.img.onload();
  out.whole = await drag(201, 221);
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["reading"] == ("measured on the rows marked -- lines the dropout compensator copied: even 19 of 21, "
                              "odd 0 of 20: the even lines look torn (outlined). Check with \"show\", then say so.")
    assert out["shown"] == ["even-10", "odd-10", "picture-10"]
    assert out["stepped"] == "even-11"
    assert out["marked"][0] == {"key": "k1", "context": True, "frame": 11, "capture": "capture-id", "rows": [200, 220]}
    assert (out["even"], out["odd"], out["whole"]) == ([200, 220], [[199, 219], [1, 9]], [201, 221])
    assert out["marked"][1].endswith("not enough to tell which field -- compare \"show: even lines\" and \"odd lines\".")


# In a browser, the page's buttons stay where they are whatever it says:
# stepping findings with descriptions of other lengths, and exploring frames
# with rows marked and without -- the measured reading there and gone, the
# title and status other lengths, a field shown alone -- moves none of them.
def test_the_buttons_stay_where_they_are(tmp_path, monkeypatch):
    sync_api = pytest.importorskip("playwright.sync_api")
    import numpy as np
    pytest.importorskip("PIL")
    frames, _ = moving_scene(down=0, along=0)
    picture = np.zeros((P.cu.H, P.cu.W, 3), np.uint8)
    picture[:, :frames[50].shape[1]] = frames[50]
    for y in range(202, 240, 2):
        picture[y] = picture[y - 2]

    def item(key, shown, donor):
        return {"key": key, "finding": key, "tape": "hi8_t", "short": "t", "time": P.bf.hms(shown / P.cu.FPS),
                "frame": shown, "frames": 1, "shown": shown, "part": [1, 1], "type": "line", "rows": [200, 201],
                "field": "even", "measured": False, "decided": "repair", "proposed": "repair", "dvd": "on DVD",
                "donor": donor, "whole": False, "fill": [196, 205], "both": [], "fill_id": "even 196-205",
                "pair": "none.jpg", "zoomed": "none.png", "dv": "server-owned.dv", "repaired": None}
    found = [item("k1", 10, ""), item("k2", 40, "a donor clean on the event's frames, by a long way of saying so " * 4)]
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [dict(i) for i in found])
    monkeypatch.setattr(P.cu, "frame_count", lambda dv: 100)
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")
    monkeypatch.setattr(P.cu, "rgb_frames", lambda *args: [picture.copy()])
    P.write_hand_rows(str(tmp_path), "k1", "hi8_t", 10, [200, 240])
    P.write_hand_rows(str(tmp_path), P.manual_key("hi8_t", 12), "hi8_t", 12, [150, 330])
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    preview = ["#explore", "[data-v=frames]", "[data-v=nothing]", "#measure", "#next", "#last", "#note"]
    explore = ["#frameBack", "#frameNext", "#frameGo", "#returnPreview", "[data-show=odd]", "[data-field=odd]",
               "#clearRows", "#next"]
    try:
        with sync_api.sync_playwright() as pw:
            try:
                browser = pw.chromium.launch()
            except Exception as exc:                      # the browser itself not installed
                pytest.skip(f"no browser for playwright: {exc}")
            for width, height in ((1366, 768), (1920, 1080)):
                page = browser.new_page(viewport={"width": width, "height": height})
                page.goto(f"http://127.0.0.1:{server.server_address[1]}/")
                page.wait_for_selector("#pos:has-text('/')")
                page.select_option("#filter", "all")
                places = {}

                def look(selectors):
                    for s in selectors:
                        box = page.locator(s).first.bounding_box()
                        places.setdefault(s, set()).add((round(box["x"]), round(box["y"])))
                for _ in found:
                    look(preview)
                    page.keyboard.press("k")
                    page.wait_for_timeout(150)
                page.keyboard.press("Home")
                page.keyboard.press("e")
                for time in ("0:00:00.334", "0:00:00.367", "0:00:00.400", "0:00:00.334"):
                    page.fill("#contextFrame", time)
                    page.click("#frameGo")
                    page.wait_for_function("document.getElementById('title').textContent.includes('" + time[3:] + "')")
                    page.wait_for_timeout(150)
                    look(explore)
                    page.keyboard.press("v")
                    page.wait_for_timeout(150)
                    look(explore)
                page.close()
                assert {s: sorted(p) for s, p in places.items() if len(p) > 1} == {}, (width, height)
            browser.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# Rows marked on a finding's own frame and said to be damaged in the field it
# fills join that fill: the other field mends them. Said to be in the other
# field, or with no field said, they are filled in both fields from the
# clean pair, which a field fill cannot mend.
def test_rows_marked_on_a_findings_frame_take_the_field_said(tmp_path, monkeypatch):
    import numpy as np
    frames, _ = moving_scene(down=0, along=0)
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    finding = {"key": "t  00:00:01.835  line rows 100-101 (1 frame(s))", "tape": "t", "short": "t",
               "time": "00:00:01.835", "frame": 55, "frames": 1, "shown": 55, "type": "line", "rows": [100, 101],
               "field": "even", "measured": False, "marked": False, "whole": False, "decided": "repair",
               "proposed": "repair", "dvd": "on DVD", "donor": "", "dv": str(dv), "capture": "capture-id",
               "repaired": None, "pair": "f55_pair.jpg", "zoomed": "f55_rows.png"}
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([dict(finding)], []))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])

    def filled(field):
        P.write_hand_rows(str(tmp_path), finding["key"], "t", 55, None)
        P.write_hand_rows(str(tmp_path), finding["key"], "t", 55, [200, 220])
        if field:
            P.write_hand_field(str(tmp_path), finding["key"], 55, field)
        (item,) = P.prepared("unused", str(tmp_path))[0]
        captured, _, from_field, first, _, _ = P.repaired_frames(item)
        k = 55 - first
        covers = lambda runs: any(a <= 200 and 220 <= b for a, b in runs)
        mended = not np.array_equal(from_field[k][200:221:2], captured[k][200:221:2])
        return covers(item["fill_by_frame"][k]), covers(item["both_by_frame"][k]), mended
    assert filled("even") == (True, False, True)
    assert filled("odd") == (False, True, False)
    assert filled("") == (False, True, False)


# A plain fill fills from the frame either side: a finding's marked frame
# there makes it measured, and it never fills from that frame, nor from the
# marked frame past it its search for a clean one comes to next -- with the
# frame either side alone known, it would; a plain fill further off keeps
# its fill and the verdicts given on it.
def test_a_plain_fill_is_measured_only_beside_a_findings_marked_frame(tmp_path, monkeypatch):
    frames, _ = moving_scene(down=0, along=0)
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")

    def line(frame, rows):
        return {"key": f"t  f{frame}  line rows {rows[0]}-{rows[1]} (1 frame(s))", "tape": "t", "short": "t",
                "time": P.bf.hms(frame / P.cu.FPS), "frame": frame, "frames": 1, "shown": frame, "type": "line",
                "rows": rows, "field": "even", "measured": False, "marked": False, "whole": False,
                "decided": "repair", "proposed": "repair", "dvd": "on DVD", "donor": "", "dv": str(dv),
                "capture": "capture-id", "repaired": None, "pair": f"f{frame}_pair.jpg", "zoomed": f"f{frame}_rows.png"}
    found = [line(55, [200, 201]), line(56, [200, 201]), line(54, [300, 301]), line(45, [300, 301])]
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([dict(x) for x in found], []))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    P.write_hand_rows(str(tmp_path), found[0]["key"], "t", 55, [200, 220])
    P.write_hand_rows(str(tmp_path), found[1]["key"], "t", 56, [200, 220])
    items = {i["frame"]: i for i in P.prepared("unused", str(tmp_path))[0]}
    marked = {55: [[200, 220]], 56: [[200, 220]]}
    assert (items[54]["measured"], items[54].get("reference_hand")) == (True, marked)
    assert (items[45]["measured"], items[45].get("reference_hand")) == (False, None)
    beside = dict(items[54], reference_hand={55: [[200, 220]]})
    P.repaired_frames(items[54])
    P.repaired_frames(beside)
    assert not {55, 56} & set(items[54]["neighbours"]) and 56 in beside["neighbours"]


def spike_at(frame, dv):
    return {"key": f"t  {P.bf.hms(frame / P.cu.FPS)}  spike (1 frame(s))", "tape": "t", "short": "t",
            "time": P.bf.hms(frame / P.cu.FPS), "frame": frame, "frames": 1, "shown": frame, "type": "spike",
            "rows": [0, 479], "field": "", "measured": True, "marked": False, "whole": False, "decided": "repair",
            "proposed": "repair", "dvd": "on DVD", "donor": "", "dv": str(dv), "capture": "capture-id",
            "repaired": None, "pair": f"f{frame}_pair.jpg", "zoomed": f"f{frame}_rows.png"}


# Frames marked for other findings near a measured one -- every second frame
# here, the frames between them clean -- are never filled from, and never
# taken into its run: each is repaired, and previewed, by its own finding,
# and the clean frames between them are not repaired at all.
def test_frames_marked_for_other_findings_stay_out_of_a_findings_run(tmp_path, monkeypatch):
    frames, rng = moving_scene(down=0, along=0)
    noisy = list(range(45, 56, 2))
    for f in noisy:
        frames[f][1::2] = rng.integers(0, 255, size=frames[f][1::2].shape)          # the odd lines
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([spike_at(55, dv)], []))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    for f in noisy[:-1]:
        P.write_hand_rows(str(tmp_path), P.manual_key("t", f), "t", f, [1, 479])
        P.write_hand_field(str(tmp_path), P.manual_key("t", f), f, "odd")
    items = {i["frame"]: i for i in P.prepared("unused", str(tmp_path))[0]}
    assert sorted(items) == noisy
    for f, item in items.items():
        P.repaired_frames(item)
        assert item["run"] == [f, 1] and item["pair_frames"] == [f], f
        assert not set(noisy) & set(item["neighbours"]), f
    assert items[55]["field"] == "odd"


# A finding the detector named no field for -- a spike, band or corrupt
# event -- fills the field you said its own frame's marked rows are damaged
# in, though the measuring finds more of the other field damaged: the rows
# found there then take both fields from the neighbouring frames.
def test_a_measured_finding_fills_the_field_said_on_its_own_frame(tmp_path, monkeypatch):
    frames, rng = moving_scene(down=0, along=0)
    frames[55][100:201:2] = rng.integers(0, 255, size=frames[55][100:201:2].shape)    # even lines
    frames[55][301:322:2] = rng.integers(0, 255, size=frames[55][301:322:2].shape)    # odd lines
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    spike = spike_at(55, dv)
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([dict(spike)], []))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])

    def filled(field):
        P.write_hand_rows(str(tmp_path), spike["key"], "t", 55, None)
        P.write_hand_rows(str(tmp_path), spike["key"], "t", 55, [300, 321])
        if field:
            P.write_hand_field(str(tmp_path), spike["key"], 55, field)
        (item,) = P.prepared("unused", str(tmp_path))[0]
        P.repaired_frames(item)
        k = 55 - item["run"][0]
        covers = lambda runs, a, b: any(x <= a and b <= y for x, y in runs)
        return item["field"], covers(item["fill_by_frame"][k], 300, 321), covers(item["both_by_frame"][k], 100, 200)
    assert filled("odd") == ("odd", True, True)
    assert filled("") == ("even", False, False)


# In a repair session, a finding every frame of which a layer of the
# session's DV made -- as its session.json pinned them, which its plan and
# run take -- is not previewed, as a run leaves it as it is, but left out,
# and said to be in one line with how to repair it on top; named with
# --repair-again, it is previewed. A repair record beside the DV that no
# layer is -- one backed out, or superseded -- leaves its frames previewed.
# Previews of the findings tree's captures keep every finding: a run there
# makes every repair again from the capture.
def test_a_session_previews_no_finding_a_layer_of_its_dv_made(tmp_path, monkeypatch):
    d = tmp_path / "previews"
    d.mkdir()

    def finding(frame):
        row = {"tape": "t", "dv_time": P.bf.hms(frame / P.cu.FPS), "dv_frame": str(frame), "type": "line",
               "rows": "100-101", "field": "even", "frames": "1", "action": "repair"}
        earlier = {"first": frame, "last": frame, "at": "2026-10-24", "output": "/x/t.dv", "how": ""}
        return {"key": P.bf.item_key(row), "tape": "t", "short": "t", "time": row["dv_time"], "frame": frame,
                "frames": 1, "shown": frame, "type": "line", "rows": [100, 101], "field": "even", "measured": False,
                "decided": "repair", "dv": "/x/t.dv", "repaired": earlier, "row": row,
                "pair": f"f{frame}.jpg", "zoomed": f"f{frame}.png"}
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([finding(30), finding(50)], []))
    (tmp_path / P.SESSION).write_text(json.dumps({"layers": [
        {"name": "t.dv-repair_20261024_100000", "frames": [30, 31]}]}))
    monkeypatch.setattr(P, "write_stills", lambda item, out: item.update(pair_frames=[item["frame"]],
                                                                          pairs=[item["pair"]], fill_id="f"))
    monkeypatch.setattr(P.cu, "stills_dir", lambda root, tape: str(tmp_path))
    shown = lambda: [i["frame"] for i in json.loads((d / "items.json").read_text())]
    said = []
    assert P.build(str(tmp_path), str(d), log=said.append) == 0
    assert shown() == [30, 50] and not P.read_left_out(str(d))
    (d / P.CAPTURE).write_text(json.dumps({"tape": "t", "dv": "/x/t.dv", "session": str(tmp_path)}))
    said.clear()
    assert P.build(str(tmp_path), str(d), log=said.append) == 0
    assert shown() == [50]
    (e,) = P.read_left_out(str(d))
    assert (e["frame"], e["why"]) == ("30", "repaired before: by t.dv-repair_20261024_100000") and P.repaired_before(e)
    assert "Repaired before, so not previewed (1): 00:00:01.001 (f30). A run leaves them as they are; to repair " \
           "one on top, build the previews with --repair-again FRAME, judge it, and plan and run with the same " \
           "--repair-again FRAME." in said
    assert not any("Not previewed, though you decided" in x for x in said) and any("1 repaired before" in x for x in said)
    P.report(str(d))
    report = (d / "REPORT.md").read_text()
    assert "## Repaired before, so not previewed (1)" in report and "## Not previewed, though decided on" not in report
    said.clear()
    assert P.build(str(tmp_path), str(d), log=said.append, again=[30, 40]) == 0
    assert shown() == [30, 50] and not P.read_left_out(str(d))
    assert "[WARN] --repair-again 40: no repair of the session's DV made that frame; it adds no preview" in said
    assert not any("--repair-again 30" in x and "WARN" in x for x in said)
    assert P.main(["build", "--findings", str(tmp_path), "--dir", str(d), "--repair-again", "30"]) == 2


# Where a frame's marked rows are damaged -- both fields, the even lines or
# the odd lines -- is kept with each of them, carried to rows marked after,
# and cleared with them; a frame with no rows marked takes none.
def test_the_field_said_for_a_marked_frame_is_kept_with_its_rows(tmp_path):
    d, key = str(tmp_path), P.manual_key("t", 55)
    with pytest.raises(ValueError, match="no rows are marked"):
        P.write_hand_field(d, key, 55, "odd")
    P.write_hand_rows(d, key, "t", 55, [200, 210])
    with pytest.raises(ValueError, match="even, odd or both"):
        P.write_hand_field(d, key, 55, "top")
    assert P.write_hand_field(d, key, 55, "odd") == "odd"
    P.write_hand_rows(d, key, "t", 55, [215, 220])                       # marked after: the same field
    P.write_hand_rows(d, P.manual_key("t", 56), "t", 56, [10, 20])
    assert P.read_hand_fields(d) == {key: {55: "odd"}}
    assert P.read_hand_rows(d)[key] == {55: [[200, 210], [215, 220]]}
    assert P.write_hand_field(d, key, 55, "") == "" and P.read_hand_fields(d) == {}
    P.write_hand_field(d, key, 55, "even")
    P.write_hand_rows(d, key, "t", 55, None)
    assert P.read_hand_fields(d) == {} and key not in P.read_hand_rows(d)


# A frame marked while exploring is repaired on the rows marked alone: what
# the measuring finds elsewhere on it -- here noise left unmarked on rows
# 400-420, as a date stamp's moving edges read -- is left as it is. With a
# field said, the neighbouring frames' repair takes that field's lines
# alone, and the other field's repair rebuilds them; with none, both
# fields are taken, and the other field cannot mend them.
def test_a_frame_marked_while_exploring_is_repaired_on_its_marked_rows_alone(tmp_path, monkeypatch):
    import numpy as np
    frames, rng = moving_scene(down=0, along=0)
    frames[55][201:220:2] = rng.integers(0, 255, size=frames[55][201:220:2].shape)    # its odd lines
    frames[55][400:421] = rng.integers(0, 255, size=frames[55][400:421].shape)        # not marked
    dv = tmp_path / "t.dv"
    dv.write_bytes(b"source identity")
    monkeypatch.setattr(P, "candidates", lambda findings, only=None: ([], {}))
    monkeypatch.setattr(P, "tape_dv", lambda findings, tape: str(dv))
    monkeypatch.setattr(P.cu, "rgb_frames", lambda dv, first, count: [frames.get(first + k) for k in range(count)])
    d, key = str(tmp_path), P.manual_key("t", 55)
    P.write_hand_rows(d, key, "t", 55, [200, 220])

    def repaired():
        item = next(i for i in P.prepared("unused", d)[0] if i["frame"] == 55)
        captured, from_frames, from_field, first, _, _ = P.repaired_frames(item)
        k = 55 - first
        changed = lambda pic: sorted(set(np.flatnonzero(np.any(pic[k] != captured[k], axis=(1, 2))).tolist()))  # noqa: E731
        return item, changed(from_frames), changed(from_field)

    item, by_frames, by_field = repaired()
    assert item["hand_field"] == "" and item["fill_by_frame"] == [[]] and item["both_by_frame"] == [[[200, 220]]]
    assert by_frames and set(by_frames) <= set(range(200, 221)) and by_field == []
    P.write_hand_field(d, key, 55, "odd")
    item, by_frames, by_field = repaired()
    assert item["field"] == "odd" and item["fill_by_frame"] == [[[200, 220]]] and item["both_by_frame"] == [[]]
    assert " odd 200-220 " in item["fill_id"]
    odd = list(range(201, 220, 2))
    assert by_field == odd and by_frames and set(by_frames) <= set(odd)


# The page's server keeps the field said for a frame explored -- only for a
# frame with rows marked -- and takes the other field's verdict on a frame
# marked so only where its preview was drawn with one field said.
def test_the_other_fields_verdict_needs_a_field_said(tmp_path, monkeypatch):
    item = {"key": P.manual_key("t", 7), "tape": "t", "dv": "server-owned.dv", "shown": 7, "manual": True,
            "hand_field": "", "fill_id": "v3 even none both 10-20"}
    monkeypatch.setattr(P.Handler, "items", lambda self, include_dv=False: [item])
    monkeypatch.setattr(P.bf, "capture_digest", lambda dv: "capture-id")
    server = P.serve(str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"

    def post(path, body):
        req = urllib.request.Request(base + path, json.dumps(dict(body, key=item["key"])).encode(),
                                     {"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=5) as response:
                return response.status, json.load(response)
        except urllib.error.HTTPError as exc:
            with exc:
                return exc.code, json.load(exc)
    try:
        field = {"context": True, "capture": "capture-id", "frame": 7}
        code, out = post("/api/rows", dict(field, field="odd"))
        assert code == 400 and "no rows are marked" in out["error"]
        P.write_hand_rows(str(tmp_path), item["key"], "t", 7, [10, 20])
        assert post("/api/rows", dict(field, field="odd")) == (200, {"saved": item["key"], "frame": 7,
                                                                     "rows": [[10, 20]], "field": "odd"})
        code, out = post("/api/review", {"verdict": "field", "note": ""})
        assert code == 400 and "say which field" in out["error"]
        item["hand_field"] = "odd"                                           # the preview drawn with it
        assert post("/api/review", {"verdict": "field", "note": ""})[0] == 200
        assert P.read_reviews(str(tmp_path))[item["key"]]["verdict"] == "field"
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


# A sideways drag over a zoomed picture moves it and marks nothing -- even
# one that went up or down a little or a lot first; one up or down marks
# rows. While exploring, f says where a frame's marked rows are damaged --
# even, odd, both again -- once it has rows marked, each press after the one
# before it saved, however fast they come. The other field's verdict on a
# frame marked so is taken only with a field said.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_the_field_of_a_marked_frame_and_a_sideways_drag(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, said = {};
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  if (url === '/api/rows' && 'field' in JSON.parse(opts.body)) {
    const body = JSON.parse(opts.body); posted.push(body); said[body.frame] = body.field;
    return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key, rows: [[200, 220]], field: body.field})});
  }
  if (url === '/api/rows') {
    const frame = JSON.parse(opts.body).frame;
    return ordinaryFetch(url, opts).then(r => r.json()).then(out => ({ok: true,
      json: () => Promise.resolve(Object.assign(out, {field: said[frame] || ''}))}));
  }
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  Object.assign(el('view'), {scrollLeft: 300, scrollTop: 40});
  els.img.onmousedown({clientX: 400, clientY: 200, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientX: 300, clientY: 205});
  for (const f of mouse.mouseup) f({clientX: 300, clientY: 205}); await wait();
  out.moved = [posted.length, els.view.scrollLeft, els.view.scrollTop];
  const gesture = async (...points) => {
    els.img.onmousedown({clientX: 400, clientY: 200, button: 0, preventDefault() {}});
    for (const [x, y] of points) for (const f of mouse.mousemove) f({clientX: x, clientY: y});
    const [x, y] = points[points.length - 1];
    for (const f of mouse.mouseup) f({clientX: x, clientY: y}); await wait();
  };
  await gesture([400, 204], [600, 204]);                  // a little up or down first, then far sideways
  await gesture([400, 220], [600, 220]);                  // further up or down first, then further sideways
  out.sideways = posted.length;
  press('e'); await wait(); els.img.onload();
  press('f'); await wait(); out.noRows = [posted.length, els.status.textContent];
  els.img.onmousedown({clientY: 200, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 220}); for (const f of mouse.mouseup) f({clientY: 220}); await wait();
  out.marked = [posted[posted.length - 1], els.status.textContent];
  press('f'); await wait(); out.even = [posted[posted.length - 1], els.status.textContent];
  press('f'); await wait(); out.odd = posted[posted.length - 1].field;
  press('f'); await wait(); out.both = posted[posted.length - 1].field;
  press('f'); press('f'); await wait(); await wait();     // two presses, the first not yet saved
  out.quick = [posted.slice(-2).map(p => p.field), els.status.textContent];
  press('Escape'); await wait();
  Object.assign(items[0], {manual: true, hand_field: ''});
  press('ArrowRight'); await wait(); press('ArrowLeft'); await wait();
  const n = posted.length; press('2'); await wait(); out.refused = [posted.length - n, buttons[1].disabled];
  items[0].hand_field = 'odd'; press('ArrowRight'); await wait(); press('ArrowLeft'); await wait();
  press('2'); await wait(); out.given = [posted[posted.length - 1].verdict, buttons[1].disabled];
  out.what = els.what.textContent;
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["moved"] == [0, 400, 35]                                     # moved, nothing marked
    assert out["sideways"] == 0
    assert out["noRows"][0] == 0 and "mark the damaged rows first" in out["noRows"][1]
    assert out["marked"][0] == {"key": "k1", "context": True, "frame": 10, "capture": "capture-id", "rows": [200, 220]}
    assert "damaged in both fields (the buttons above change it)" in out["marked"][1]
    assert out["even"][0] == {"key": "k1", "context": True, "frame": 10, "capture": "capture-id", "field": "even"}
    assert out["even"][1].startswith("f10: damaged in the even lines -- the next build can repair those lines")
    assert out["odd"] == "odd" and out["both"] == ""
    assert out["quick"][0] == ["even", "odd"] and out["quick"][1].startswith("f10: damaged in the odd lines")
    assert out["refused"] == [0, True] and out["given"] == ["field", False]
    assert "while exploring the capture, in the odd lines" in out["what"]


# The page's "finished: stop the page" button: the server answers, then
# stops -- serve_forever returns, as Ctrl-C in the terminal would make it.
def test_the_page_can_be_stopped_from_the_page(tmp_path):
    server = P.serve(str(tmp_path))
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


# What needs no key: the last entry has a button; while exploring, the field
# a frame's marked rows are damaged in is set by its own button -- the one
# clicked, not the next one; "finished: stop the page" saves and stops it.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_the_last_entry_the_field_and_stopping_have_buttons(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch;
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  if (url === '/api/rows' && 'field' in JSON.parse(opts.body)) {
    const body = JSON.parse(opts.body); posted.push(body);
    return Promise.resolve({ok: true, json: () => Promise.resolve({saved: body.key, rows: [[200, 220]], field: body.field})});
  }
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  await els.last.onclick(); out.last = els.pos.textContent;
  await els.first.onclick(); out.first = els.pos.textContent;
  await els.explore.onclick(); await wait(); els.img.onload();
  els.fieldButtons.onclick({target: {dataset: {field: 'odd'}}}); await wait();
  out.unmarked = [posted.length, els.status.textContent];
  els.img.onmousedown({clientY: 200, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 220}); for (const f of mouse.mouseup) f({clientY: 220}); await wait();
  const field = async f => { els.fieldButtons.onclick({target: {dataset: {field: f}}}); await wait();
    return [posted[posted.length - 1].field, els.status.textContent]; };
  out.odd = await field('odd'); out.oddAgain = await field('odd'); out.both = await field('');
  els.fieldButtons.onclick({target: {}}); await wait(); out.besides = posted.length;
  els.returnPreview.onclick && els.returnPreview.onclick();
  await els.stop.onclick(); await wait();
  out.stopped = [posted[posted.length - 1], els.status.textContent];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["last"] == "3 / 3" and out["first"] == "1 / 3"
    assert out["unmarked"][0] == 0 and "mark the damaged rows first" in out["unmarked"][1]
    assert out["odd"][0] == "odd" and out["odd"][1].startswith("f10: damaged in the odd lines")
    assert out["oddAgain"][0] == "odd"                                      # the one clicked, not the next
    assert out["both"][0] == "" and "damaged in both fields" in out["both"][1]
    assert out["besides"] == 4                     # the mark and three fields; a click beside the buttons: nothing
    assert out["stopped"][0] == {} and out["stopped"][1].startswith("stopped: close this tab")


# "finished: stop the page" stops only once every change is saved. A note
# the server refuses keeps the page open, stays in its box, and is sent again
# by the next click. A change made just before the click -- rows marked while
# a slower save is on its way -- goes out before the stop, in the order made.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_finished_waits_for_every_change_to_be_saved(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refuse = true;
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  const body = opts && opts.body ? JSON.parse(opts.body) : {};
  if (url === '/api/review' && refuse) {
    order.push('review refused');
    return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  if (url === '/api/rows' && 'field' in body) {
    order.push('field ' + body.field);
    return new Promise(res => setTimeout(() => res({ok: true, json: () =>
      Promise.resolve({saved: body.key, rows: [[200, 220]], field: body.field})}), 60));
  }
  order.push(url === '/api/rows' ? 'rows ' + body.rows : url.slice(5));
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  els.note.value = 'typed, refused'; els.note.oninput();
  await els.stop.onclick();
  out.refused = [order.splice(0), els.note.value, els.status.textContent];
  refuse = false;
  await els.stop.onclick();
  out.retried = [order.splice(0), els.status.textContent];
  await els.explore.onclick(); await wait(); els.img.onload();
  const drag = (a, b) => { els.img.onmousedown({clientY: a, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: b}); for (const f of mouse.mouseup) f({clientY: b}); };
  drag(200, 220); await wait();
  els.fieldButtons.onclick({target: {dataset: {field: 'odd'}}});      // slow, still on its way
  drag(230, 240);                                                     // marked at once
  await els.stop.onclick();                                           // clicked at once
  out.ordered = order.splice(0);
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["refused"][0] == ["review refused"]                          # no stop asked for
    assert out["refused"][1] == "typed, refused" and out["refused"][2].startswith("not stopped: 1 change(s)")
    assert out["retried"][0] == ["review", "stop"] and out["retried"][1].startswith("stopped: close this tab")
    assert out["ordered"] == ["rows 200,220", "field odd", "rows 230,240", "stop"]


# A refused note replaced by a later one that is saved is never sent again:
# "finished" sends the later one, and stops.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_a_refused_change_replaced_since_is_not_sent_again(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, notes = [];
let refuse = true;
global.fetch = (url, opts) => {
  if (url === '/api/review') {
    notes.push((refuse ? 'refused: ' : 'saved: ') + JSON.parse(opts.body).note);
    if (refuse) return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  if (url === '/api/stop') notes.push('stop');
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  els.note.value = 'first'; els.note.oninput();
  await els.stop.onclick();
  refuse = false;
  els.note.value = 'second'; els.note.oninput();
  await els.stop.onclick();
  console.log(JSON.stringify({notes, status: els.status.textContent}));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["notes"] == ["refused: first", "saved: second", "stop"] and out["status"].startswith("stopped")


# A clear that is saved makes the marks refused before it on that frame
# moot, and a mark that is saved an earlier refused clear: "finished" never
# sends them again, so rows cleared do not come back, nor marks saved go --
# on a finding's own frame and on one explored alike.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_rows_cleared_or_marked_since_are_not_undone_by_an_old_retry(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refuse = null;
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  const body = opts && opts.body ? JSON.parse(opts.body) : {};
  const label = url === '/api/rows' ? (body.clear ? 'clear' : 'rows ' + body.rows) : url.slice(5);
  if (refuse && label.startsWith(refuse)) {
    refuse = null; order.push(label + ' refused');
    return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  order.push(label);
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  const drag = async (a, b) => { els.img.onmousedown({clientY: a, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: b}); for (const f of mouse.mouseup) f({clientY: b}); await wait(); };
  Object.assign(els.img, {naturalHeight: 510, offsetHeight: 510, offsetWidth: 2312,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 510, width: 2312})});
  refuse = 'rows'; await drag(230, 251);                              // refused
  await els.clearRows.onclick(); await els.stop.onclick();             // the clear saved: the mark is moot
  out.finding = order.splice(0);
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  await els.explore.onclick(); await wait(); els.img.onload();
  refuse = 'rows'; await drag(200, 210);                              // refused
  await els.clearRows.onclick(); await wait();                         // saved
  await drag(220, 230);                                                // saved
  refuse = 'clear'; await els.clearRows.onclick(); await wait();       // refused
  await drag(240, 250);                                                // saved: the clear is moot
  await els.stop.onclick();
  out.explored = order.splice(0);
  out.status = els.status.textContent;
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["finding"] == ["rows 200,221 refused", "clear", "stop"]
    assert out["explored"] == ["rows 200,210 refused", "clear", "rows 220,230", "clear refused", "rows 240,250", "stop"]
    assert out["status"].startswith("stopped")


# Verdicts given one after another and all refused leave the one the server
# last confirmed shown -- here none: nothing highlighted, the entry not
# reviewed -- and "finished" sends again the latest alone.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_refused_verdicts_leave_the_confirmed_one(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refuse = true;
global.fetch = (url, opts) => {
  if (url === '/api/review') {
    const v = JSON.parse(opts.body).verdict;
    order.push('review ' + v + (refuse ? ' refused' : ''));
    if (refuse) return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  if (url === '/api/stop') order.push('stop');
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  press('1'); press('2'); await wait(); await wait();
  out.refused = [lit(), items[0].verdict, els.status.textContent];
  await els.stop.onclick();
  out.stillOpen = [order.splice(0), lit()];
  refuse = false;
  await els.stop.onclick();
  out.saved = [order.splice(0), lit(), items[0].verdict];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["refused"][0] == [] and out["refused"][1] == ""            # none shown, not reviewed
    assert out["stillOpen"] == [["review frames refused", "review field refused", "review field refused"], []]
    assert out["saved"] == [["review field", "stop"], ["field"], "field"]


# A change sent again keeps what it makes moot: a mark and a clear refused,
# then on "finished" the mark refused again and the clear saved -- the clear
# still makes the mark moot, and the page stops. And rows marked while
# exploring belong to the tape's frame, not to the finding explored from: a
# mark refused through one finding is made moot by a clear of that frame
# saved through another.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_moot_marks_stay_moot_through_retries_and_across_findings(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refusals = {};
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  const body = opts && opts.body ? JSON.parse(opts.body) : {};
  const kind = url === '/api/rows' ? (body.clear ? 'clear' : 'rows') : url.slice(5);
  const label = kind === 'rows' ? 'rows ' + body.rows + ' f' + body.frame : kind === 'clear' ? 'clear f' + body.frame : kind;
  if (refusals[kind] > 0) {
    refusals[kind] -= 1; order.push(label + ' refused');
    return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  order.push(label);
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  const drag = async (a, b) => { els.img.onmousedown({clientY: a, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: b}); for (const f of mouse.mouseup) f({clientY: b}); await wait(); };
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  await els.explore.onclick(); await wait(); els.img.onload();
  refusals = {rows: 2, clear: 1};
  await drag(200, 210); await els.clearRows.onclick(); await wait();
  await els.stop.onclick();
  out.retried = [order.splice(0), els.status.textContent];
  refusals = {rows: 1};
  await drag(220, 230);                                                // refused, explored from k1
  press('Escape'); await wait(); press('ArrowRight'); await wait();     // to k2
  els.contextFrame.value = '10'; await els.frameGo.onclick(); await wait(); els.img.onload();
  await els.clearRows.onclick(); await wait();                          // frame 10 cleared, explored from k2
  await els.stop.onclick();
  out.across = [order.splice(0), els.status.textContent];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["retried"][0] == ["rows 200,210 f10 refused", "clear f10 refused",
                                 "rows 200,210 f10 refused", "clear f10", "stop"]
    assert out["retried"][1].startswith("stopped")
    assert out["across"][0] == ["rows 220,230 f10 refused", "clear f10", "stop"]
    assert out["across"][1].startswith("stopped")


# A clear made moot by a mark saved after it still takes the refused marks
# before it: rows 200-210 marked (refused), the frame cleared (refused),
# rows 240-250 marked (saved) -- "finished" sends nothing again, and the rows
# saved are 240-250 alone; on a frame explored and on a finding's own alike.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_a_clear_made_moot_still_takes_the_marks_before_it(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refusals = {};
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  const body = opts && opts.body ? JSON.parse(opts.body) : {};
  const kind = url === '/api/rows' ? (body.clear ? 'clear' : 'rows') : url.slice(5);
  const label = kind === 'rows' ? 'rows ' + body.rows : kind;
  if (refusals[kind] > 0) {
    refusals[kind] -= 1; order.push(label + ' refused');
    return Promise.resolve({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  }
  order.push(label);
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  const drag = async (a, b) => { els.img.onmousedown({clientY: a, button: 0, preventDefault() {}});
    for (const f of mouse.mousemove) f({clientY: b}); for (const f of mouse.mouseup) f({clientY: b}); await wait(); };
  // A finding's own frame: rows as the picture has them, under its label band.
  Object.assign(els.img, {naturalHeight: 510, offsetHeight: 510, offsetWidth: 2312,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 510, width: 2312})});
  refusals = {rows: 1, clear: 1};
  await drag(230, 240); await els.clearRows.onclick(); await wait(); await drag(270, 280);
  await els.stop.onclick();
  out.finding = [order.splice(0), marks['k1 shown'], els.status.textContent];
  // A frame explored.
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  await els.explore.onclick(); await wait(); els.img.onload();
  refusals = {rows: 1, clear: 1};
  await drag(200, 210); await els.clearRows.onclick(); await wait(); await drag(240, 250);
  await els.stop.onclick();
  out.explored = [order.splice(0), marks['k1 10'], els.status.textContent];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    band = P.cu.LABEL_BAND
    assert out["finding"][0] == [f"rows {230 - band},{240 - band} refused", "clear refused",
                                 f"rows {270 - band},{280 - band}", "stop"]
    assert out["finding"][1] == [[270 - band, 280 - band]] and out["finding"][2].startswith("stopped")
    assert out["explored"][0] == ["rows 200,210 refused", "clear refused", "rows 240,250", "stop"]
    assert out["explored"][1] == [[240, 250]] and out["explored"][2].startswith("stopped")


# A change sent again keeps its place in the order changes were made: a
# clear refused, then rows 240-250 marked and "finished" clicked while that
# save is on its way, refused too -- the old clear, saved at last, makes
# moot only marks made before it. The page stays open with the mark kept,
# and the next "finished" saves it: the rows saved are 240-250.
@pytest.mark.skipif(not shutil.which("node"), reason="node runs the page's script")
def test_an_old_change_sent_again_does_not_cancel_a_newer_one(tmp_path):
    actions = r"""
const ordinaryFetch = global.fetch, order = [];
let refuseClear = 1, slowRefusedRows = 1;
global.fetch = (url, opts) => {
  if (url.startsWith('/api/context?')) {
    const frame = +new URL('http://localhost' + url).searchParams.get('frame');
    return Promise.resolve({ok: true, json: () => Promise.resolve({frame, total: 100, time: 't', capture: 'capture-id',
      rows: [], field: '', image: 'picture-' + frame})});
  }
  const body = opts && opts.body ? JSON.parse(opts.body) : {};
  const kind = url === '/api/rows' ? (body.clear ? 'clear' : 'rows') : url.slice(5);
  const label = kind === 'rows' ? 'rows ' + body.rows : kind;
  const refused = () => ({ok: false, json: () => Promise.resolve({error: 'disk full'})});
  if (kind === 'clear' && refuseClear > 0) { refuseClear -= 1; order.push(label + ' refused'); return Promise.resolve(refused()); }
  if (kind === 'rows' && slowRefusedRows > 0) {
    slowRefusedRows -= 1;
    return new Promise(res => setTimeout(() => { order.push(label + ' refused'); res(refused()); }, 60));
  }
  order.push(label);
  return ordinaryFetch(url, opts);
};
setTimeout(async () => {
  const out = {};
  Object.assign(els.img, {naturalHeight: 480, offsetHeight: 480, offsetWidth: 720,
    getBoundingClientRect: () => ({top: 0, left: 0, height: 480, width: 720})});
  await els.explore.onclick(); await wait(); els.img.onload();
  await els.clearRows.onclick(); await wait();                          // refused
  els.img.onmousedown({clientY: 240, button: 0, preventDefault() {}});
  for (const f of mouse.mousemove) f({clientY: 250}); for (const f of mouse.mouseup) f({clientY: 250});
  await els.stop.onclick();                                             // while the mark's save is on its way
  out.first = [order.splice(0), marks['k1 10'] || [], els.status.textContent];
  await els.stop.onclick();
  out.second = [order.splice(0), marks['k1 10'], els.status.textContent];
  console.log(JSON.stringify(out));
}, 20);
"""
    script = re.search(r"<script>(.*)</script>", P.PAGE, re.S).group(1)
    (tmp_path / "page.js").write_text(script)
    (tmp_path / "harness.js").write_text(PAGE_HARNESS.split("setTimeout(async () => {")[0] + actions)
    result = subprocess.run(["node", str(tmp_path / "harness.js"), str(tmp_path / "page.js")],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    out = json.loads(result.stdout.strip().splitlines()[-1])
    assert out["first"][0] == ["clear refused", "rows 240,250 refused", "clear"]       # no stop: the mark kept
    assert out["first"][1] == [] and out["first"][2].startswith("not stopped: 1 change(s)")
    assert out["second"][0] == ["rows 240,250", "stop"]
    assert out["second"][1] == [[240, 250]] and out["second"][2].startswith("stopped")
