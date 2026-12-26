"""Tests for review_repairs.py: each repaired place shown as stills, then in
motion as captured beside repaired, from the repaired DV and the record's
frames as captured, with a DV the record did not make refused."""
import hashlib
import importlib.util
import json
import os
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
spec = importlib.util.spec_from_file_location("review_repairs", HERE / "review_repairs.py")
R = importlib.util.module_from_spec(spec)
spec.loader.exec_module(R)

pytestmark = pytest.mark.skipif(not shutil.which("ffmpeg"), reason="ffmpeg makes the capture and the motion")

FRAME = 120000
REPAIRED = (10, 12, 100)          # two places: 10 and 12 together, 100 alone

MPV = """#!/usr/bin/env python3
import json, os, shutil, sys
calls = os.environ["CALLS"]
n = len([f for f in os.listdir(calls) if f.endswith(".argv.json")])
args = sys.argv[1:]
opts = dict(kv.split("=", 1) for a in args if a.startswith("--script-opts=")
            for kv in a[len("--script-opts="):].split(","))
files = [a for a in args if not a.startswith("--")]
for f in files:
    if f.endswith(".mkv"):
        shutil.copy(f, os.path.join(calls, f"{n:02d}.mkv"))
shutil.copy(opts["rr-data"], os.path.join(calls, f"{n:02d}.data.json"))
json.dump({"argv": args, "files": files, "opts": opts}, open(os.path.join(calls, f"{n:02d}.argv.json"), "w"))
codes = os.environ.get("CODES", "").split(",")
code = int(codes[n]) if n < len(codes) and codes[n] else int(os.environ["NEXT"])
if code in (int(opts["rr-go"]), int(opts["rr-stop"])):     # left by q or Q, as the overlay does
    open(opts["rr-view"], "w").write(f"0.{n + 1}00000 0.000000 0.000000\\n")
sys.exit(code)
"""


def frame_of(path, n):
    with open(path, "rb") as fh:
        fh.seek(n * FRAME)
        return fh.read(FRAME)


@pytest.fixture
def repaired(tmp_path, monkeypatch):
    """A four-second capture, its repaired copy (frames 10, 12 and 100 given
    frame 0's picture) and the record apply_repairs.py leaves beside it."""
    capture = tmp_path / "capture.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001",
                    "-t", "4", "-an", "-target", "ntsc-dv", "-y", str(capture)], check=True)
    folder = tmp_path / "archive & été"
    folder.mkdir()
    dv = folder / "capture_repaired.dv"
    data = bytearray(capture.read_bytes())
    for n in REPAIRED:
        data[n * FRAME:(n + 1) * FRAME] = data[:FRAME]
    dv.write_bytes(data)
    record = folder / "capture.dv-repair_20261023_200000"
    (record / "original").mkdir(parents=True)
    (record / "stills").mkdir()
    frames = []
    for n in REPAIRED:
        (record / "original" / f"f{n:07d}.dv").write_bytes(frame_of(capture, n))
        (record / "stills" / f"f{n:07d}.jpg").write_bytes(b"still")
        frames.append({"frame": n, "time": R.hms(n),
                       "findings": [{"finding": "a"}] + ([{"finding": "b"}] if n == 12 else []),
                       "how": "from the neighbouring frames" + ("; 2 findings, their mean on rows 202-210" if n == 12
                                                                 else ""),
                       "rows": [[200, 200], [202, 210]], "original": f"original/f{n:07d}.dv",
                       "segments_kept": 0 if n == 100 else 200,
                       "still": f"stills/f{n:07d}.jpg",
                       "repaired_sha256": hashlib.sha256(frame_of(dv, n)).hexdigest()})
    (record / R.RECORD).write_text(json.dumps({
        "frame_bytes": FRAME, "output": {"name": dv.name, "size": len(data)}, "frames": frames}))
    calls = tmp_path / "calls"
    calls.mkdir()
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "mpv").write_text(MPV)
    (bin_dir / "mpv").chmod(0o755)
    monkeypatch.setenv("PATH", f"{bin_dir}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("CALLS", str(calls))
    monkeypatch.setenv("NEXT", str(R.NEXT))                     # q on every window, unless CODES says
    return {"capture": capture, "dv": dv, "record": record, "calls": calls}


def calls(folder):
    return [{**json.loads(p.read_text()), "data": json.loads(Path(str(p).replace(".argv", ".data")).read_text())}
            for p in sorted(folder.glob("*.argv.json"))]


def luma(path, width, n):
    """Frame n of a video, its luma plane, as rows of bytes."""
    np = pytest.importorskip("numpy")
    raw = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(path), "-vf", f"select=eq(n\\,{n})",
                          "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "gray", "-"],
                         check=True, capture_output=True).stdout
    return np.frombuffer(raw, np.uint8).reshape(480, width)


def test_a_repairs_rows_are_a_few_spans():
    assert R.spans([[204, 204], [200, 200], [202, 202], [210, 220], [300, 301]]) == [(200, 204), (210, 220), (300, 301)]


@pytest.mark.skipif(not shutil.which("mpv"), reason="mpv draws the overlay")
def test_both_fields_of_a_frame_are_that_frame(tmp_path):
    """With d each field is shown in turn: the overlay must name the frame
    both come from, though the second is half a frame on and the clip's
    timestamps are whole milliseconds."""
    import re
    dv = tmp_path / "capture.dv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001",
                    "-t", "1", "-an", "-target", "ntsc-dv", "-y", str(dv)], check=True)
    clip = tmp_path / "clip.mkv"
    R.side_by_side(str(dv), str(dv), str(clip), {})
    (tmp_path / "overlay.lua").write_text(R.OVERLAY)
    (tmp_path / "place.json").write_text(json.dumps({"place": "p", "summary": "", "frames": {}}))
    run = subprocess.run(["mpv", "--vo=null", "--no-config", "--frames=24", "--pause=no",
                          "--vf=yadif=mode=send_field:parity=bff", f"--script={tmp_path / 'overlay.lua'}",
                          "--msg-level=all=no,overlay=debug",
                          f"--script-opts=rr-data={tmp_path / 'place.json'},rr-view={tmp_path / 'view'},rr-first=100",
                          str(clip)], capture_output=True, text=True, timeout=60)
    shown = {float(t): int(f) for f, t in re.findall(r"frame shown: f(\d+) at ([0-9.]+)", run.stdout + run.stderr)}
    assert len(shown) >= 16
    for t, f in shown.items():
        assert f == 100 + int(t * 30000 / 1001 + 0.05), (t, f)        # the second field still its own frame's
    assert sum(1 for t, f in shown.items() if (t * 30000 / 1001) % 1 > 0.3) >= 8   # second fields were seen


def test_frames_within_the_gap_are_one_place():
    assert R.places([100, 12, 10, 160, 161], 60) == [[10, 12], [100, 160, 161]]
    assert R.places([], 60) == []


def test_each_place_shows_its_stills_then_captured_beside_repaired_slowed(repaired, capsys):
    assert R.main([str(repaired["record"])]) == 0
    stills, motion, stills_2, motion_2 = calls(repaired["calls"])
    record = repaired["record"]
    assert stills["files"] == [str(record / "stills" / "f0000010.jpg"), str(record / "stills" / "f0000012.jpg")]
    assert stills_2["files"] == [str(record / "stills" / "f0000100.jpg")]
    for call in (motion, motion_2):
        assert {"--speed=0.2", "--loop-file=inf", "--pause=no"} <= set(call["argv"])
    for call in (stills, motion, stills_2, motion_2):
        assert {"--quiet", "--msg-level=all=error"} <= set(call["argv"])   # the windows speak, not mpv
        assert "--video-align-y=-1" in call["argv"]                          # the text in a band below the picture
    assert f"--video-margin-ratio-bottom={R.BAND['stills']}" in stills["argv"]
    assert f"--video-margin-ratio-bottom={R.BAND['motion']}" in motion["argv"]
    for call in (stills, motion, stills_2, motion_2):
        assert call["opts"]["rr-go"] == str(R.NEXT) and call["opts"]["rr-stop"] == str(R.STOP)
    # Zoom and pan go on from window to window of the same kind.
    assert "--video-zoom=0.1" in stills_2["argv"] and "--video-zoom=0.2" in motion_2["argv"]
    assert not any(a.startswith("--video-zoom") for a in stills["argv"] + motion["argv"])
    # What the windows say of each place and frame.
    assert stills["data"] == motion["data"] == {
        "place": "place 1 of 2", "summary": "1 combined", "frames": {
            "10": {"how": "from the neighbouring frames", "rows": "rows 200-210", "combined": False, "whole": False},
            "12": {"how": "from the neighbouring frames", "rows": "rows 200-210", "combined": True, "whole": False}}}
    assert stills_2["data"]["summary"] == "1 whole picture re-encoded" and stills_2["data"]["frames"]["100"]["whole"]
    assert motion["opts"]["rr-first"] == "0" and motion["opts"]["rr-count"] == "43"   # frames 0..42 on the timeline
    # The terminal: a line a place.
    out = capsys.readouterr().out
    assert out.splitlines() == [
        "capture_repaired.dv: 3 repaired frame(s) in 2 place(s); look closest at place 1 (00:00:00.334) and "
        "place 2 (00:00:03.337).",
        "Each window shows its keys at first (h shows them again); q goes on, Q stops.",
        "Place 1 of 2 00:00:00.334 to 00:00:00.400: 2 frame(s) -- 1 combined",
        "Place 2 of 2 at 00:00:03.337: 1 frame(s) -- 1 whole picture re-encoded",
        "",
        "Review finished: 2 places shown.",
        "This repair is not waiting in the work folder: there is nothing to copy back."]
    # The first place's motion: frames 0..42 (a second either side, cut at
    # the start), as captured left, the repair right.
    clip = repaired["calls"] / "01.mkv"
    for n in (5, 10, 12):
        frame = luma(clip, 720 + R.SPLIT + 720, n)
        assert (frame[:, :720] == luma(repaired["capture"], 720, n)).all()
        assert (frame[:, 720 + R.SPLIT:] == luma(repaired["dv"], 720, n)).all()
    assert (luma(clip, 720 + R.SPLIT + 720, 10)[:, :720] != luma(repaired["dv"], 720, 10)).any()
    # Between them, a repaired frame's rows marked; black on every other row and frame.
    gap = slice(720, 720 + R.SPLIT)
    for n, marked in ((5, False), (10, True), (12, True)):
        frame = luma(clip, 720 + R.SPLIT + 720, n)
        assert (frame[200:211, gap] > 40).all() == marked and (frame[300:, gap] < 30).all()
    # Still interlaced bottom field first, as the DV: in the stream and each frame.
    # bt is ffmpeg's label for interleaved bottom-first frames (Matroska
    # FieldOrder 14), which the tools here read as bottom field first.
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-read_intervals", "%+#3",
                            "-show_entries", "stream=field_order:frame=interlaced_frame,top_field_first",
                            "-of", "json", str(clip)], check=True, capture_output=True, text=True).stdout
    probe = json.loads(probe)
    assert probe["streams"][0]["field_order"] == "bt"
    assert {(f["interlaced_frame"], f["top_field_first"]) for f in probe["frames"]} == {(1, 0)}
    assert "parity=bff" in R.MOTION_KEYS and "r script-message rr-jump" in R.MOTION_KEYS
    assert "RIGHT script-message rr-next" in R.STILLS_KEYS                  # past the last still: the motion
    assert "q script-message rr-quit go" in R.VIEW_KEYS and "h script-message rr-help" in R.VIEW_KEYS


def test_a_repair_waiting_in_the_work_folder_ends_with_how_to_archive_it(repaired, tmp_path, capsys, monkeypatch):
    # The fixture's folder as apply_repairs.py's work folder for the tape, verified.
    folder, archive = repaired["dv"].parent, tmp_path / "archive"
    archive.mkdir()
    # The archive's drive kept read-only, as an archive drive is.
    monkeypatch.syspath_prepend(str(HERE))
    import apply_repairs
    drive = os.path.realpath(archive)
    while not os.path.ismount(drive):
        drive = os.path.dirname(drive)
    (tmp_path / "fstab").write_text(f"UUID=x {drive} ext4 ro 0 1\n")
    monkeypatch.setattr(apply_repairs, "FSTAB", str(tmp_path / "fstab"))
    previews, findings = tmp_path / "my previews", tmp_path / "my findings"
    (folder / R.STATE).write_text(json.dumps({"stage": "verified", "source": {"path": str(archive / "capture.dv")},
                                              "out": repaired["dv"].name, "artifacts": repaired["record"].name,
                                              "previews": str(previews), "findings": str(findings), "to": None}))
    assert R.main(["--work", str(folder.parent), "--stills-only"]) == 0
    out = capsys.readouterr().out
    steps = out[out.index("If all repairs look good, copy them to the archive drive:"):].splitlines()
    commands = [shlex.split(line) for line in steps if line.startswith("   ") and ("cp" in line or "run" in line)]
    assert ["cp", "--preserve=timestamps", str(repaired["dv"]), f"{archive}/"] in commands
    assert ["cp", "-r", "--preserve=timestamps", str(repaired["record"]), f"{archive}/"] in commands
    assert f"   sudo mount -o remount,ro {drive}" in steps
    # Verifying, then the next tape: each with the run's own work folder, findings and previews.
    verify, following = [c for c in commands if c[0] == "python3"]
    options = ["--work", str(folder.parent), "--findings", str(findings), "--previews", str(previews)]
    assert verify[2:] == ["run", *options, "--tape", folder.name] and following[2:] == ["run", *options]
    assert steps[steps.index("2. Verify the archived copy:") + 3:][:2] == [
        "   After verification succeeds, the working copy of the DV and its sidecar folder",
        f"   are deleted from {folder}."]
    assert steps[-2:] == ["If a repair needs changes, keep the working files. Update its verdict",
                          "in the preview page, then plan and run the repair again."]
    # Once a later run has moved on, the same record is not the one waiting.
    (folder / R.STATE).write_text(json.dumps({"stage": "returned", "source": {"path": str(archive / "capture.dv")},
                                              "out": repaired["dv"].name, "artifacts": "another"}))
    assert R.next_steps(str(repaired["record"])) == [
        "This record is not the repair waiting in the work folder: there is nothing to copy back."]


def test_motion_only_starts_at_the_place_named(repaired):
    assert R.main([str(repaired["record"]), "--motion-only", "--start", "2", "--speed", "0.25"]) == 0
    (motion,) = calls(repaired["calls"])
    assert motion["files"][0].endswith(".mkv") and "--speed=0.25" in motion["argv"]
    assert motion["opts"]["rr-first"] == "70"                    # frame 100 less a second


def test_Q_stops_the_review(repaired, monkeypatch, capsys):
    monkeypatch.setenv("CODES", str(R.STOP))
    assert R.main([str(repaired["record"])]) == 0
    assert len(calls(repaired["calls"])) == 1
    assert "Stopped at place 1 of 2; --start 1" in capsys.readouterr().out


def test_a_window_closed_leaves_its_place_not_reviewed(repaired, monkeypatch, capsys):
    monkeypatch.setenv("CODES", f"{R.NEXT},{R.NEXT},{R.NEXT},0")  # place 2's motion window closed
    assert R.main([str(repaired["record"])]) == 1
    said = capsys.readouterr()
    assert "place 2 is not reviewed; --start 2" in said.err and "place(s) shown" not in said.out


def test_a_player_failure_is_not_a_review(repaired, monkeypatch, capsys):
    monkeypatch.setenv("CODES", f"{R.NEXT},2")                   # the motion could not be played
    assert R.main([str(repaired["record"])]) == 1
    assert len(calls(repaired["calls"])) == 2
    said = capsys.readouterr()
    assert "status 2" in said.err and "place(s) shown" not in said.out


def test_dv_named_goes_with_the_record_found_in_the_work_folder(repaired, tmp_path):
    (tmp_path / "work" / "tape").mkdir(parents=True)
    (tmp_path / "work" / "tape" / R.STATE).write_text(json.dumps(
        {"stage": "verified", "artifacts": str(repaired["record"]), "out": "not here.dv"}))
    assert R.main(["--work", str(tmp_path / "work"), "--dv", str(repaired["dv"]), "--stills-only"]) == 0
    assert len(calls(repaired["calls"])) == 2


def test_a_dv_the_record_did_not_make_is_refused(repaired, capsys):
    with open(repaired["dv"], "r+b") as fh:                    # frame 12 backed out
        fh.seek(12 * FRAME)
        fh.write(frame_of(repaired["capture"], 12))
    assert R.main([str(repaired["record"])]) == 1
    assert "f12 in" in capsys.readouterr().err
    assert calls(repaired["calls"]) == []


def test_the_tape_waiting_in_the_work_folder_is_found(tmp_path):
    work = tmp_path / "work"
    for tape, stage in (("waiting", "verified"), ("returned", "returned"), ("begun", "rendered")):
        (work / tape).mkdir(parents=True)
        (work / tape / R.STATE).write_text(json.dumps({"stage": stage, "artifacts": "art", "out": "out.dv"}))
    assert R.find_record(str(work), None) == (str(work / "waiting" / "art"), str(work / "waiting" / "out.dv"))
    (work / "second").mkdir()
    (work / "second" / R.STATE).write_text(json.dumps({"stage": "written", "artifacts": "a", "out": "o.dv"}))
    with pytest.raises(R.Refused, match="--tape"):
        R.find_record(str(work), None)
    assert R.find_record(str(work), "second")[1] == str(work / "second" / "o.dv")
    with pytest.raises(R.Refused, match="no tape"):
        R.find_record(str(work), "returned")
