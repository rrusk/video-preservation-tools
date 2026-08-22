"""Tests for dv_repair_view.py: every repaired frame of the DVs beside it
found from their sidecar folders, shown before and after its repair with
the frames around it, layers followed by checksum, and everything left out
named -- read only, from a copy kept beside the captures."""
import gzip
import hashlib
import importlib.util
import json
import os
import random
import shutil
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
spec = importlib.util.spec_from_file_location("dv_repair_view", HERE / "dv_repair_view.py")
V = importlib.util.module_from_spec(spec)
spec.loader.exec_module(V)

FB = 120000


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_record(sidecar, before, after, frames, dv_name, made_on, when=None, extra=None):
    """A sidecar folder as apply_repairs.py leaves it: `before` and `after`
    the whole file's frames, `frames` those repaired."""
    (sidecar / "original").mkdir(parents=True)
    (sidecar / "repaired").mkdir()
    entries = []
    for f in frames:
        (sidecar / "original" / f"f{f:07d}.dv").write_bytes(before[f])
        (sidecar / "repaired" / f"f{f:07d}.dv").write_bytes(after[f])
        entries.append({"frame": f, "time": V.clock(f), "how": "from the other field", "rows": [[1, 1], [3, 3], [5, 5]],
                        "findings": [{"finding": f"t  {V.clock(f)}  line rows 2-5 (1 frame(s))", "verdict": "field"}],
                        "original": f"original/f{f:07d}.dv", "repaired": f"repaired/f{f:07d}.dv",
                        "original_sha256": sha(before[f]), "repaired_sha256": sha(after[f])})
    with gzip.open(sidecar / "source_frames.sha256.gz", "wt", encoding="ascii") as fh:
        fh.write("".join(sha(d) + "\n" for d in before))
    record = {"version": 2, "frame_bytes": FB, "source": {"path": made_on, "sha256": sha(b"".join(before))},
              "output": {"name": dv_name, "sha256": sha(b"".join(after)), "size": len(after) * FB},
              "supersedes": [], "frames": entries}
    if when:
        record["repaired_at"] = when
    record.update(extra or {})
    (sidecar / "repair_record.json").write_text(json.dumps(record))
    return record


def changed(frames, which, rng):
    out = list(frames)
    for f in which:
        frame = bytearray(out[f])
        frame[1000:60000] = rng.randbytes(59000)
        out[f] = bytes(frame)
    return out


def make_layers(folder, total=10):
    """A capture repaired three times in turn, each on the file the one
    before made: frame 3, then frame 5, then frames 3 and 5 again. Their
    dates run backwards, so only the checksums give the order."""
    rng = random.Random("layers")
    states = [[rng.randbytes(FB) for _ in range(total)]]
    dv = folder / "hi8_t_repaired.dv"
    sidecars = []
    for made_on, stamp, when, frames in (("hi8_t.dv", "20260101_000000", "2026-03-01T00:00:00+00:00", (3,)),
                                         (dv.name, "20260201_000000", "2026-02-01T00:00:00+00:00", (5,)),
                                         (dv.name, "20260301_000000", "2026-01-01T00:00:00+00:00", (3, 5))):
        after = changed(states[-1], frames, rng)
        sidecar = folder / f"{made_on}-repair_{stamp}"
        write_record(sidecar, states[-1], after, frames, dv.name, made_on, when)
        states.append(after)
        sidecars.append(sidecar.name)
    dv.write_bytes(b"".join(states[-1]))
    return SimpleNamespace(dv=dv, states=states, sidecars=sidecars)


def make_one(folder, name="hi8_u", frames=(3, 7), total=10):
    rng = random.Random(name)
    before = [rng.randbytes(FB) for _ in range(total)]
    after = changed(before, frames, rng)
    dv = folder / f"{name}_repaired.dv"
    dv.write_bytes(b"".join(after))
    sidecar = folder / f"{name}.dv-repair_20260101_000000"
    write_record(sidecar, before, after, frames, dv.name, f"{name}.dv", "2026-01-01T00:00:00+00:00")
    return SimpleNamespace(dv=dv, before=before, after=after, sidecar=sidecar)


def put(path, n, data):
    with open(path, "r+b") as fh:
        fh.seek(n * FB)
        fh.write(data)


def test_rows_are_written_as_runs_and_every_other_line_as_a_field():
    assert V.rows_text([[1, 1], [3, 3], [5, 5]]) == "1-5 (odd lines)"
    assert V.rows_text([[0, 0], [2, 2]]) == "0-2 (even lines)"
    assert V.rows_text([[4, 9], [12, 12]]) == "4-9, 12"
    assert V.rows_text([[2, 290], [292, 292], [294, 294], [300, 302]]) == "2-290, 292-294 (even lines), 300-302"
    assert V.rows_text([[7, 7]]) == "7"


def test_positions_are_typed_as_times_or_frame_numbers():
    for typed in ("0:07:19.739", "7:19.739", "439.739", "13179", " 00:07:19.739 "):
        assert V.parse_position(typed) == 13179, typed
    assert V.parse_position("1:03:54.330") == 114915
    assert V.clock(13179) == "00:07:19.739" and V.clock(114915) == "01:03:54.330"
    for bad in ("", "7:xx", "-3", "1:2:3:4", "7:19.7.3", ":5", "1e3"):
        with pytest.raises(ValueError, match="not a time or a frame number"):
            V.parse_position(bad)


def test_layers_are_ordered_by_checksum_and_a_frame_repaired_again_says_so(tmp_path):
    a = make_layers(tmp_path)
    tapes, left_out, _ = V.tapes_at(str(tmp_path))
    assert left_out == [] and [t.name for t in tapes] == ["hi8_t_repaired.dv"]
    tape = tapes[0]
    assert [r.name for r in tape.records] == a.sidecars                # by checksum, though dated backwards
    first, second, third = tape.records
    assert third.parent is second and second.parent is first and first.parent is None
    v = V.view(tape, 3, third)
    assert v.before.data == a.states[2][3] and v.after.data == a.states[3][3]
    assert v.before.label.startswith("BEFORE THIS REPAIR") and "on top of" in v.lines[1]
    assert any(x.startswith("Left picture: as the 2026-03-01 repair left it") for x in v.lines)
    latest = "The DV holds this frame now: as repaired by the 2026-01-01 repair, the latest of it"
    assert latest in v.lines
    v = V.view(tape, 3, first)
    assert v.before.data == a.states[0][3] and v.after.data == a.states[1][3]
    assert v.before.label.startswith("AS CAPTURED") and "Left picture: as captured" in v.lines
    assert latest in v.lines                                           # the DV as it is, whichever repair is shown
    put(a.dv, 3, a.states[1][3])
    assert "The DV holds this frame now: as the 2026-03-01 repair made it: the later repair of it is switched " \
           "off" in V.view(tape, 3, first).lines
    v = V.view(tape, 5)                                                # unchosen: the latest repair of it
    assert v.record is third and v.before.data == a.states[2][5]


def test_what_the_dv_holds_is_read_from_the_dv_not_assumed(tmp_path):
    a = make_one(tmp_path)
    tape = V.tapes_at(str(a.dv))[0][0]

    def holds():
        return next(x for x in V.view(tape, 7).lines if x.startswith("The DV holds"))
    assert holds().endswith(": as repaired")
    put(a.dv, 7, a.before[7])
    assert "as captured: the repair is switched off" in holds()
    v = V.view(tape, 7)
    assert v.before.data == a.before[7] and v.after.data == a.after[7]   # from the sidecar either way
    put(a.dv, 7, b"\0" * FB)
    assert "NEITHER as captured nor as any repair made it" in holds()


def test_a_frame_no_repair_changed_is_the_dvs_own_on_both_sides(tmp_path):
    a = make_one(tmp_path)
    tape = V.tapes_at(str(tmp_path))[0][0]
    v = V.view(tape, 5, tape.records[0], anchor=3)
    assert v.record is None and v.before.data == v.after.data == a.after[5]
    assert v.before.label.startswith("NOT REPAIRED") and v.rows == []
    assert v.lines[-1] == f"2 frames after the repaired frame at {V.clock(3)}"
    v = V.view(tape, 10)                                               # one past the last frame
    assert v.before.data is None and v.before.note == "past the end of the DV"


def test_a_kept_copy_not_as_recorded_is_named_not_shown(tmp_path):
    a = make_one(tmp_path)
    (a.sidecar / "repaired" / "f0000007.dv").write_bytes(b"\1" * FB)
    (a.sidecar / "original" / "f0000003.dv").unlink()
    tape = V.tapes_at(str(tmp_path))[0][0]
    v = V.view(tape, 7)
    assert v.after.data is None and "repaired/f0000007.dv is not the frame its record names" in v.after.note
    assert v.before.data == a.before[7]
    v = V.view(tape, 3)
    assert v.before.data is None and "original/f0000003.dv cannot be read" in v.before.note


def test_what_is_left_out_is_named(tmp_path):
    a = make_one(tmp_path)
    old = tmp_path / "hi8_u.dv-repair_20250101_000000"
    write_record(old, a.before, a.after, (3,), a.dv.name, "hi8_u.dv")
    record = json.loads((a.sidecar / "repair_record.json").read_text())
    record["supersedes"] = [str(old / "repair_record.json")]
    (a.sidecar / "repair_record.json").write_text(json.dumps(record))
    broken = tmp_path / "hi8_v.dv-repair_20260101_000000"
    broken.mkdir()
    (broken / "repair_record.json").write_text("{")
    (tmp_path / "hi8_w.dv-repair_20260101_000000").mkdir()
    (a.sidecar / "original" / "f0000004.dv").write_bytes(a.before[4])
    tapes, left_out, folder = V.tapes_at(str(tmp_path))
    assert [r.name for t in tapes for r in t.records] == [a.sidecar.name]
    said = "\n".join(left_out)
    assert f"{old.name}: superseded by {a.sidecar.name}" in said
    assert f"{broken.name}: its repair_record.json cannot be read" in said
    assert "hi8_w.dv-repair_20260101_000000: holds no repair_record.json" in said
    assert f"{a.sidecar.name}: original/f0000004.dv -- not a frame its record lists as repaired" in said
    listed = V.listing(tapes, left_out, folder)
    assert "Left out:" in listed and all(f"  {x}" in listed for x in left_out)


def test_an_earlier_tools_record_is_listed_and_shown_without_its_before(tmp_path):
    rng = random.Random("v1")
    capture = [rng.randbytes(FB) for _ in range(10)]
    first = changed(capture, (2,), rng)
    dv = tmp_path / "hi8_x_repaired.dv"
    v1 = tmp_path / "hi8_x.dv-repair_20260701_000000"
    v1.mkdir()
    (v1 / "repair_record.json").write_text(json.dumps({
        "version": 1, "repaired_at": "2026-07-01T00:00:00+00:00", "mode": "video-only", "frame_bytes": FB,
        "original": "/somewhere/hi8_x.dv", "donor": "/elsewhere/recapture.dv", "output": f"/somewhere/{dv.name}",
        "original_start_frame": 2, "original_end_frame": 2, "donor_start_frame": 57, "donor_end_frame": 57,
        "output_sha256": sha(b"".join(first))}))
    second = changed(first, (2, 6), rng)
    write_record(tmp_path / f"{dv.name}-repair_20261001_000000", first, second, (2, 6), dv.name, dv.name,
                 "2026-10-01T00:00:00+00:00")
    dv.write_bytes(b"".join(second))
    tape = V.tapes_at(str(dv))[0][0]
    old, new = tape.records
    assert not old.kept and new.parent is old
    v = V.view(tape, 2, old)
    assert v.before.data is None and "this repair was made by an earlier tool" in v.before.note
    assert v.before.label.startswith("AS CAPTURED: NOT KEPT")
    assert v.after.data == first[2]                       # its own output: the later repair's input
    assert "frame 57 of a recapture (recapture.dv)" in v.lines[2]
    assert "Left picture: not kept by this repair" in v.lines
    listed = "\n".join(V.listing([tape], [], str(tmp_path)))
    assert "repaired 2026-07-01: 1 frame" in listed and "made by an earlier tool" in listed
    assert "repaired 2026-10-01, on top of the 2026-07-01 repair: 2 frames" in listed


def run_copy(folder, *args, cwd=None):
    return subprocess.run([sys.executable, "-I", str(folder / "dv_repair_view.py"), *args], cwd=cwd or folder,
                          capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)


def test_a_copy_kept_beside_the_captures_lists_every_repair_without_the_repository(tmp_path):
    archive = tmp_path / "archive"
    archive.mkdir()
    make_layers(archive)
    make_one(archive)
    shutil.copy2(HERE / "dv_repair_view.py", archive)
    before = sorted((str(p), p.stat().st_mtime_ns) for p in archive.rglob("*"))
    got = run_copy(archive, "--list")
    assert got.returncode == 0, got.stderr
    assert got.stdout.splitlines()[0].endswith(": 6 frames of 2 DVs")
    for f in (3, 5, 7):
        assert f"{V.clock(f)}  f{f}  from the other field" in got.stdout
    assert "found: line rows 2-5 (1 frame(s)), beginning" in got.stdout
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    again = run_copy(archive, "--list", cwd=elsewhere)                # no repairs here: its own folder
    assert again.returncode == 0 and again.stdout == got.stdout
    assert sorted((str(p), p.stat().st_mtime_ns) for p in archive.rglob("*")) == before   # nothing written


def test_nothing_to_show_and_a_misplaced_at_are_refused(tmp_path):
    shutil.copy2(HERE / "dv_repair_view.py", tmp_path)
    got = run_copy(tmp_path, str(tmp_path))
    assert got.returncode == 1 and "no repair folders" in got.stderr
    make_one(tmp_path)
    make_one(tmp_path, name="hi8_y")
    got = run_copy(tmp_path, str(tmp_path / "other.dv"))
    assert got.returncode == 1 and "no repair record beside it names it" in got.stderr
    got = run_copy(tmp_path, str(tmp_path), "--at", "0:01")
    assert got.returncode == 2 and "--at needs one DV" in got.stderr


# ---------------------------------------------------------------- pictures

needs_ffmpeg = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg not installed")


def dv_frames(source, n):
    """`n` NTSC DV frames of an ffmpeg test source, picture only."""
    spec = source + (":" if "=" in source else "=") + "size=720x480:rate=30000/1001"
    run = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", spec,
                          "-frames:v", str(n), "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-f", "dv", "pipe:1"],
                         capture_output=True, check=True, timeout=60)
    assert len(run.stdout) == n * FB
    return [run.stdout[i * FB:(i + 1) * FB] for i in range(n)]


def make_playable(folder, total=12, frames=(4, 7)):
    before = dv_frames("testsrc2", total)
    red = dv_frames("color=c=red", 1)[0]
    after = [red if f in frames else d for f, d in enumerate(before)]
    dv = folder / "hi8_p_repaired.dv"
    dv.write_bytes(b"".join(after))
    write_record(folder / "hi8_p.dv-repair_20260101_000000", before, after, frames, dv.name, "hi8_p.dv",
                 "2026-01-01T00:00:00+00:00")
    return SimpleNamespace(dv=dv, before=before, after=after)


@needs_ffmpeg
def test_frames_are_decoded_whole_and_one_field_shows_each_line_twice():
    frames = dv_frames("testsrc2", 2)
    pictures = V.decode(frames, 720, 480)
    assert [len(p) for p in pictures] == [720 * 480 * 3] * 2 and pictures[0] != pictures[1]
    # One undecodable among them: named as such, never shown as a neighbour's picture.
    got = V.decode([frames[0], b"\0" * FB, frames[1]], 720, 480)
    assert got == [pictures[0], None, pictures[1]]
    stride = 720 * 3
    rgb = bytes(range(256)) * (720 * 480 * 3 // 256)
    row = [rgb[y * stride:(y + 1) * stride] for y in range(480)]
    even, odd = V.one_field(rgb, 720, 480, 0), V.one_field(rgb, 720, 480, 1)
    assert len(even) == len(odd) == len(rgb)
    for y in (0, 2, 478):
        assert even[y * stride:(y + 1) * stride] == even[(y + 1) * stride:(y + 2) * stride] == row[y]
        assert odd[y * stride:(y + 1) * stride] == odd[(y + 1) * stride:(y + 2) * stride] == row[y + 1]


def test_fit_window_takes_the_largest_enlargement_that_fits_and_never_shrinks():
    assert V.fit_scale(3740, 1800, 720, 480, 2) == (5, 2)            # a 4K window, side by side: 1800x1200 each
    assert V.fit_scale(3740, 1800, 720, 480, 1) == (7, 2)            # blink: one picture, as tall as fits
    assert V.fit_scale(2100, 700, 720, 480, 2) == (4, 3)
    assert V.fit_scale(1500, 600, 720, 480, 2) == (1, 1)
    assert V.fit_scale(500, 300, 720, 480, 2) == (1, 1)              # too small even at 1: scrolled, not shrunk
    for room in ((3740, 1800), (2100, 700), (9000, 9000)):
        a, b = V.fit_scale(*room, 720, 480, 2)
        assert a >= b and a <= V.MAX_ZOOM and b <= 3


def test_the_bar_above_the_list_sits_just_under_the_pictures():
    # A 4K window: 2030 high for pictures and list, the list wanting 210.
    assert V.divider_at(2030, 210, 3825, 16, 720, 480, 2) == V.BAND + 1200 + 16 + V.SLACK     # 1800x1200 each
    assert V.divider_at(2030, 210, 3825, 16, 720, 480, 1) == V.BAND + 1680 + 16 + V.SLACK     # blink: 2520x1680
    assert V.divider_at(2030, 210, 3825, 16, 720, 480, 2, (2, 1)) == V.BAND + 960 + 16 + V.SLACK
    assert V.divider_at(560, 210, 1300, 16, 720, 480, 2) == 560 - 210 - V.SASH    # small: the list keeps its height


@pytest.fixture
def window_root():
    if V.tk is None:
        pytest.skip("tkinter not installed")
    try:
        root = V.tk.Tk()
    except V.tk.TclError as exc:
        pytest.skip(f"no display: {exc}")
    root.withdraw()
    yield root
    try:
        root.destroy()
    except V.tk.TclError:
        pass                                                          # closed by the test


# Tk enlarges a/b times by repeating each pixel a times, then keeping every
# b-th. Every line of the picture must survive, each where the red marks
# beside it say -- a field-only fault lies in single lines.
def test_an_enlarged_picture_keeps_every_line_where_its_marks_are_drawn(window_root):
    rows = 9
    ppm = b"P6 2 %d 255\n" % rows + b"".join(bytes([20 * r, 255 - 20 * r, r]) * 2 for r in range(rows))
    for a, b in ((5, 2), (4, 3), (8, 3), (7, 2), (3, 1), (1, 1)):
        img = V.tk.PhotoImage(master=window_root, format="ppm", data=ppm)
        if a > 1:
            img = img.zoom(a)
        if b > 1:
            img = img.subsample(b)
        assert img.height() == V.shown(rows, a, b) and img.width() == V.shown(2, a, b)
        for r in range(rows):
            top, bottom = V.shown(r, a, b), V.shown(r + 1, a, b)
            assert bottom > top, (a, b, r)
            assert all(tuple(img.get(0, y)) == (20 * r, 255 - 20 * r, r) for y in range(top, bottom)), (a, b, r)


@needs_ffmpeg
def test_the_window_steps_goes_to_a_time_and_blinks(tmp_path, window_root):
    make_playable(tmp_path)
    tapes, left_out, folder = V.tapes_at(str(tmp_path))
    w = V.Window(window_root, tapes, left_out, folder)
    try:
        assert (w.pos, w.anchor) == (4, 4) and len(w.images) == 2
        assert w.current.before.label.startswith("AS CAPTURED") and w.current.after.label.startswith("REPAIRED")
        w.step(1)
        assert w.pos == 5 and w.current.record is None and w.current.lines[-1].startswith("1 frame after")
        w.back()
        assert w.pos == 4
        w.next_repair(1)
        window_root.update()
        assert (w.pos, w.anchor) == (7, 7)
        w.next_repair(1)
        assert w.status.get() == "That is the last repaired frame."
        w.entry.insert(0, "0:00:00.200")                              # frame 6, nearest repair frame 7
        w.go()
        window_root.update()                                          # Tk's own report of the selection
        assert (w.pos, w.anchor) == (6, 7) and "nearest repair is at 00:00:00.234, 1 frame later" in w.status.get()
        w.next_repair(-1)
        w.entry.delete(0, "end")
        w.entry.insert(0, "11")
        w.go()
        window_root.update()
        assert (w.pos, w.anchor) == (11, 7)
        w.step(1)
        assert w.pos == 11 and w.status.get() == "That is the DV's last frame."
        w.entry.delete(0, "end")
        w.entry.insert(0, "soon")
        w.go()
        assert "not a time or a frame number" in w.status.get() and w.pos == 11
        for lines, zoom, mode in (("even", "2", "side"), ("odd", "3", "blink"), ("all", "fit", "blink")):
            w.lines.set(lines)
            w.zoom.set(zoom)
            w.mode.set(mode)
            w.rezoom()
            assert len(w.images) == 2
        assert w.blink_job is not None
        shown = w.blink_shown
        w.tick()
        assert w.blink_shown != shown
        w.quit_button.invoke()
    finally:
        w.close()                                                     # again: does nothing
    assert w.blink_job is None and w.closed
    with pytest.raises(V.tk.TclError):
        window_root.winfo_exists()                                    # Quit shut the window


# The window is withdrawn here, so the room the pictures have is set by hand.
@needs_ffmpeg
def test_fit_window_refits_and_centres_when_the_window_changes_size(tmp_path, window_root):
    make_playable(tmp_path)
    tapes, left_out, folder = V.tapes_at(str(tmp_path))
    w = V.Window(window_root, tapes, left_out, folder)
    room = [3740, 1800]
    w.canvas.winfo_width = lambda: room[0]
    w.canvas.winfo_height = lambda: room[1]

    def placed():
        """Each picture's size and where its left edge is."""
        return [(i.width(), i.height(), w.canvas.coords(item)[0]) for i, item in
                zip(w.images, (j for j in w.canvas.find_all() if w.canvas.type(j) == "image"))]
    try:
        assert w.zoom.get() == "fit" and w.drawn_scale == (1, 1)     # withdrawn: no room yet
        w.on_resize()
        assert w.resize_job is not None and w.drawn_scale == (1, 1)  # not until the window stops changing
        w.refit()
        left = (3740 - (2 * (2 * V.MARGIN + 1800) + V.GAP)) // 2
        assert w.drawn_scale == (5, 2) and placed() == [
            (1800, 1200, left + V.MARGIN), (1800, 1200, left + 3 * V.MARGIN + 1800 + V.GAP)]
        marks = [w.canvas.coords(i) for i in w.canvas.find_withtag("after")
                 if w.canvas.type(i) == "rectangle" and w.canvas.itemcget(i, "fill") == V.MARK]
        assert {(m[1], m[3]) for m in marks} == {(V.BAND + V.shown(r, 5, 2), V.BAND + V.shown(r + 1, 5, 2))
                                                 for r in (1, 3, 5)}
        room[:] = [2100, 700]
        w.on_resize()
        w.refit()
        assert w.drawn_scale == (4, 3) and [p[:2] for p in placed()] == [(960, 640)] * 2
        w.zoom.set("2")
        w.rezoom()
        room[:] = [9000, 9000]
        w.on_resize()
        w.refit()
        left = (9000 - (2 * (2 * V.MARGIN + 1440) + V.GAP)) // 2
        assert w.drawn_scale == (2, 1) and placed()[0] == (1440, 960, left + V.MARGIN)   # 2x stays, centred
        room[:] = [500, 300]
        w.zoom.set("fit")
        w.rezoom()
        assert w.drawn_scale == (1, 1) and placed()[0] == (720, 480, V.MARGIN)        # too small: scrolled
        bars = []
        w.panes.winfo_height = lambda: 2030
        w.panes.winfo_width = lambda: 3840
        w.below.winfo_reqheight = lambda: 210
        w.ys.winfo_reqwidth = lambda: 15
        w.xs.winfo_reqheight = lambda: 16
        w.panes.sashpos = lambda i, at=None: bars.append(at) if at is not None else (bars or [0])[-1]
        w.place_divider()
        assert bars == [V.BAND + 1200 + 16 + V.SLACK]
        w.mode.set("blink")
        w.remode()
        assert bars[-1] == V.BAND + 1680 + 16 + V.SLACK               # the bar moves with the pictures
        w.zoom.set("2")
        w.rezoom()
        assert bars[-1] == V.BAND + 960 + 16 + V.SLACK
        w.divider_dragged()
        w.mode.set("side")
        w.zoom.set("fit")
        w.remode()
        w.rezoom()
        assert bars[-1] == V.BAND + 960 + 16 + V.SLACK and len(bars) == 3   # dragged: left where it was put
    finally:
        w.close()
    assert w.blink_job is None and w.resize_job is None
    with pytest.raises(V.tk.TclError):
        window_root.winfo_exists()                                    # Close shut the window
