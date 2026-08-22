"""Tests for apply_repairs.py: the repairs accepted on the previews made on a
copy of the capture -- video alone, every other frame the capture's -- and
checked, copied back, verified and backed out."""
import hashlib
import importlib.util
import io
import json
import os
import shlex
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
spec = importlib.util.spec_from_file_location("apply_repairs", HERE / "apply_repairs.py")
A = importlib.util.module_from_spec(spec)
spec.loader.exec_module(A)
P = A.P

pytestmark = pytest.mark.skipif(not shutil.which("ffmpeg"), reason="ffmpeg makes and repairs the capture")


def make_dv(path, adjacent=False, still=False):
    """Two seconds of a test picture with a bright line on row 200 alone,
    an even line, in frame 30 alone: a dropout on one field of one frame.
    `still`: colour bars, every frame the same, with no dropout at all."""
    damage = "drawbox=x=0:y=200:w=720:h=1:color=white@1:t=fill:enable='eq(n,30)'"
    if adjacent:
        damage += ",drawbox=x=0:y=240:w=720:h=5:color=white@1:t=fill:enable='eq(n,29)'"
    source = "smptebars" if still else "testsrc2"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", f"{source}=size=720x480:rate=30000/1001",
                    "-t", "2", *([] if still else ["-vf", damage]), "-an",
                    "-target", "ntsc-dv", "-y", str(path)], check=True)


def frame(path, n):
    with open(path, "rb") as fh:
        fh.seek(n * A.FRAME_BYTES)
        return fh.read(A.FRAME_BYTES)


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


@pytest.fixture
def reviewed(tmp_path, monkeypatch, request):
    """A capture with two findings -- a line on frame 30, another over
    frames 45-46 -- previewed, and every frame of both given "good from
    the neighbouring frames". Indirect parametrization may give the
    capture's "name" (hi8_t.dv) and ask for a "still" one (make_dv)."""
    pytest.importorskip("PIL")
    given = getattr(request, "param", {})
    capture = tmp_path / "capture"
    capture.mkdir()
    dv = capture / given.get("name", "hi8_t.dv")
    make_dv(dv, still=given.get("still", False))
    findings = tmp_path / "findings"
    (findings / "hi8_t").mkdir(parents=True)
    (findings / "hi8_t" / "events.json").write_text(json.dumps({"input": str(dv), "events": []}))
    rows = [{"tape": "hi8_t", "dv_time": "00:00:01.001", "dv_frame": "30", "type": "line", "rows": "200-203",
             "field": "even", "frames": "1", "action": "repair", "verdict": "on DVD", "shown_frame": "30", "donor": ""},
            {"tape": "hi8_t", "dv_time": "00:00:01.502", "dv_frame": "45", "type": "line", "rows": "100-101",
             "field": "odd", "frames": "2", "action": "repair", "verdict": "on DVD", "shown_frame": "46", "donor": ""}]
    decided = {P.bf.item_key(r): P.bf.Decision(("repair",), "") for r in rows}
    monkeypatch.setattr(P.bf, "listed_rows", lambda root: rows)
    monkeypatch.setattr(P.bf, "shared_decisions", lambda root: decided)
    previews = tmp_path / "previews"
    assert P.build(str(findings), str(previews), log=lambda *a: None) == 0
    items = json.loads((previews / "items.json").read_text())
    for i in items:
        P.write_review(str(previews), i["key"], i["tape"], "frames", "", i["fill_id"])
    return {"dv": dv, "findings": str(findings), "previews": str(previews), "work": str(tmp_path / "work"),
            "capture": capture, "items": items}


# The repaired picture's video segments that differ from the frame's own
# picture encoded are taken, each with the frame's block ids; every other
# segment keeps its bytes, and the header, subcode, VAUX and audio blocks
# are the frame's.
def test_a_repair_replaces_only_the_video_segments_it_changes():
    import numpy as np
    rng = np.random.default_rng(3)
    planes = [rng.integers(16, 235, size=(A.H, w), dtype=np.uint8) for w in (A.W, A.CW, A.CW)]
    original = A.encode_dv(planes)
    A.check_layout(original)
    captured = A.decode_yuv(original)
    repaired_planes = [p.copy() for p in captured]
    for p in repaired_planes:
        p[200:210] = 128                                                 # ten rows filled
    repaired, taken = A.splice(original, A.encode_dv(captured), A.encode_dv(repaired_planes))
    assert A.same_but_video(original, repaired) and repaired != original
    assert 0 < len(taken) < 270
    got = A.decode_yuv(repaired)
    assert A.psnr(got[0][200:210], repaired_planes[0][200:210]) > 25
    others = [y for y in range(A.H) if not 200 <= y < 210]
    assert A.psnr(got[0][others], captured[0][others]) > 35


def test_frames_two_findings_repair_take_each_ones_rows():
    import numpy as np
    captured = np.zeros((A.H, A.W, 3), np.uint8)
    one, two = captured.copy(), captured.copy()
    one[10:20], two[15:30] = 100, 200
    rgb, rows, overlap = A.merge_parts(captured, [{"rgb": one, "rows": set(range(10, 20))},
                                                  {"rgb": two, "rows": set(range(15, 30))}])
    assert rows == set(range(10, 30)) and overlap == set(range(15, 20))
    assert (rgb[10:15] == 100).all() and (rgb[15:20] == 150).all() and (rgb[20:30] == 200).all()
    assert (rgb[30:] == 0).all() and (rgb[:10] == 0).all()
    assert A.spans([234, 236, 238, 240]) == "234-240 (even lines)" and A.spans(range(5, 9)) == "5-8"
    assert A.output_name("/x/hi8_t.dv") == "hi8_t_repaired.dv"
    assert A.output_name("/x/hi8_t_repaired.dv") == "hi8_t_repaired.dv"


# The whole round: planned, copied, repaired in place, every frame checked;
# a stop for the copy back; the copy there checked and the work folder's
# freed; the repair read as one made before; verified on the drive, and
# backed out -- a frame, then all, leaving the capture byte for byte.
def test_a_tape_is_repaired_copied_back_and_backed_out(reviewed):
    dv, work = reviewed["dv"], reviewed["work"]
    plan = A.plan_tapes(reviewed["findings"], reviewed["previews"], log=lambda *a: None)["hi8_t"]
    assert [f["frame"] for f in plan["frames"]] == [30, 45, 46] and not plan["refused"]
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    t = A.Tape(work, "hi8_t")
    assert t.stage == "verified" and t.state["out"] == "hi8_t_repaired.dv"
    copy = Path(t.copy)
    assert copy.stat().st_size == dv.stat().st_size and copy.stat().st_mtime_ns == dv.stat().st_mtime_ns
    for n in range(dv.stat().st_size // A.FRAME_BYTES):
        if n in (30, 45, 46):
            assert A.same_but_video(frame(dv, n), frame(copy, n)) and frame(dv, n) != frame(copy, n)
        else:
            assert frame(dv, n) == frame(copy, n)                         # the capture's own, byte for byte
    before, after = (A.decode_yuv(frame(p, 30))[0][200].mean() for p in (dv, copy))
    assert before > after + 40                                           # the bright line repaired
    art = Path(t.artifacts)
    record = json.loads((art / "repair_record.json").read_text())
    assert record["source"]["sha256"] == digest(dv) and record["output"]["sha256"] == digest(copy)
    assert [f["frame"] for f in record["frames"]] == [30, 45, 46]
    f30 = record["frames"][0]
    assert f30["findings"][0]["verdict"] == "frames" and 0 < f30["segments_replaced"] < 270
    assert (art / f30["original"]).read_bytes() == frame(dv, 30) and (art / f30["repaired"]).read_bytes() == frame(copy, 30)
    assert (art / f30["still"]).exists() and (art / "README.md").exists()
    readme = (art / "README.md").read_text()
    assert "original on the left, repaired on the right" in readme
    assert f"[compare]({f30['still']})" in readme
    assert "original full capture, previews, and working `state.json` are not needed" in readme
    assert "input to this run" in readme and '"$archive"/' in readme
    # The standalone copies kept with the captures are named for whoever finds the folder.
    assert "## Without the repository" in readme and "dv_repair_view.py" in readme \
        and "dv_repair_toggle.py status" in readme
    assert len(A.read_manifest(str(art / A.MANIFEST))) == dv.stat().st_size // A.FRAME_BYTES
    assert any("cp --preserve=timestamps" in x for x in said)
    instructions = "\n".join(said)
    assert "1. Review before copying back" in instructions and str(art / "original") in instructions
    review = shlex.split(next(line.strip() for line in said if "review_repairs.py" in line))
    assert review[0] == "python3" and review[-1] == str(art)
    assert "dual_compare.sh" not in instructions and "xdg-open" not in instructions   # one way to compare
    # Verifying the copy back, then the next tape: each with this run's work folder, findings and previews.
    options = ["--work", work, "--findings", os.path.abspath(reviewed["findings"]), "--previews", reviewed["previews"]]
    runs = [shlex.split(line) for line in said if line.startswith("   python3 ") and " run" in line]
    assert [c[2:] for c in runs] == [["run", *options, "--tape", "hi8_t"], ["run", *options]]
    assert "mkdir -p" not in instructions
    archived_command = next(line for line in readme.splitlines() if "dual_compare.sh --aligned" in line)
    assert str(copy) not in readme and '"$archive"/' in archived_command
    undo = shlex.split(next(line.strip() for line in said if " backout --dv " in line))
    assert undo[undo.index("--dv") + 1] == str(reviewed["capture"] / copy.name)
    assert undo[undo.index("--record") + 1] == str(reviewed["capture"] / art.name)
    # Run again before the copy back: still waiting.
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert any("waiting to be copied back" in x for x in said) and copy.exists()
    # Copied back beside the capture: checked, and the work folder's copy and artifacts deleted.
    shutil.copy2(copy, reviewed["capture"])
    shutil.copytree(art, reviewed["capture"] / art.name)
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "returned" and not copy.exists() and not art.exists()
    # Only checked: none of what repairing it would do is said.
    assert not any("before copying the DV back" in x or "will replace an existing" in x for x in said)
    # The retained README still names existing inputs after the working copy is removed.
    resolved = subprocess.run(["bash", "-c", 'archive=$1\nset -- ' + archived_command +
                               '\nprintf "%s\\0" "$@"', "check", str(reviewed["capture"])],
                              capture_output=True, check=True).stdout.decode().split("\0")[:-1]
    assert resolved[-2:] == [str(dv), str(reviewed["capture"] / copy.name)]
    assert all(Path(path).is_file() for path in resolved[-2:])
    assert any(x.startswith("Every tape is done") for x in said)
    assert [(r["first"], r["last"]) for r in P.earlier_repairs(str(dv))] == [(30, 30), (45, 46)]
    there, record_dir = str(reviewed["capture"] / "hi8_t_repaired.dv"), str(reviewed["capture"] / art.name)
    assert A.verify_command(there, record_dir, log=said.append) == 0
    assert A.backout(there, record_dir, [30], log=said.append) == 0
    assert frame(there, 30) == frame(dv, 30) and frame(there, 45) != frame(dv, 45)
    said.clear()
    assert A.verify_command(there, record_dir, log=said.append) == 0 and "1 backed out" in said[-1]
    assert A.backout(there, record_dir, log=said.append) == 0
    assert digest(there) == digest(dv) and "byte for byte" in said[-1]
    assert [len(e["frames"]) for e in json.loads(Path(record_dir, "backout.json").read_text())] == [1, 2]
    # A frame neither as repaired nor as captured: nothing is written.
    data = bytearray(Path(there).read_bytes())
    data[45 * A.FRAME_BYTES + 6000] ^= 0xFF
    Path(there).write_bytes(bytes(data))
    assert A.backout(there, record_dir, log=said.append) == 1 and "nothing written" in said[-1]
    assert A.verify_command(there, record_dir, log=said.append) == 1


# A run stopped -- Ctrl-C, or a STOP file -- takes up where it left off:
# the frames made already are not made again.
def test_a_run_stopped_takes_up_where_it_left_off(reviewed, monkeypatch):
    work = reviewed["work"]
    os.makedirs(work)
    Path(work, "STOP").touch()
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert any(x.startswith("Stopped before hi8_t") for x in said) and not Path(work, "STOP").exists()
    made, real = [], A.render_frame

    def stopped(t, fr):
        if len(made) == 1:
            raise KeyboardInterrupt
        made.append(fr["frame"])
        return real(t, fr)
    monkeypatch.setattr(A, "render_frame", stopped)
    with pytest.raises(KeyboardInterrupt):
        A.run(reviewed["findings"], reviewed["previews"], work, log=said.append)
    t = A.Tape(work, "hi8_t")
    assert t.stage == "copied" and list(A.frames_done(t)) == [30]
    monkeypatch.setattr(A, "render_frame", lambda t, fr: made.append(fr["frame"]) or real(t, fr))
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert made == [30, 45, 46] and A.Tape(work, "hi8_t").stage == "verified"


# What was not judged is not written: a fill other than the one the verdict
# was given on, a repair apart from the still you saw, a frame an earlier
# repair already made in the capture copied. A tape with any refused is not
# begun; an earlier repair made on the capture into the same name is
# superseded, and said to be.
def test_frames_not_as_judged_are_refused(reviewed):
    findings, previews, items = reviewed["findings"], reviewed["previews"], reviewed["items"]
    one = next(i for i in items if i["shown"] == 30)
    P.write_review(previews, one["key"], one["tape"], "frames", "", "v3 even 1-2")
    plan = A.plan_tapes(findings, previews, log=lambda *a: None)["hi8_t"]
    assert [f for f, _, why in plan["refused"] if "no longer the one" in why] == [30]
    said = []
    assert A.run(findings, previews, reviewed["work"], log=said.append) == 1
    assert not Path(reviewed["work"], "hi8_t").exists()
    P.write_review(previews, one["key"], one["tape"], "frames", "", one["fill_id"])
    from PIL import Image
    still = Path(previews, "stills", "hi8_t", one["pair"])
    as_seen = still.read_bytes()
    img = Image.open(still).convert("RGB")
    side = P.MARK_MARGIN + A.W + P.MARK_MARGIN
    img.paste((0, 255, 0), (side + P.cu.PAIR_GAP + P.MARK_MARGIN, P.cu.LABEL_BAND + 190,
                            side + P.cu.PAIR_GAP + P.MARK_MARGIN + A.W, P.cu.LABEL_BAND + 215))
    img.save(still, quality=93)
    plan = A.plan_tapes(findings, previews, log=lambda *a: None)["hi8_t"]
    assert [f for f, _, why in plan["refused"] if "levels from the preview" in why] == [30]
    still.write_bytes(as_seen)
    dv, capture = reviewed["dv"], reviewed["capture"]
    made_into = capture / "hi8_s.dv-repair_20260101_000000"
    made_into.mkdir()
    (made_into / "repair_record.json").write_text(json.dumps({
        "original": str(capture / "hi8_s.dv"), "output": str(dv), "original_start_frame": 45, "original_end_frame": 46}))
    made_on = capture / "hi8_t.dv-repair_20260102_000000"
    made_on.mkdir()
    (made_on / "repair_record.json").write_text(json.dumps({
        "original": str(dv), "output": str(capture / "hi8_t_repaired.dv"), "original_start_frame": 30,
        "original_end_frame": 30}))
    plan = A.plan_tapes(findings, previews, log=lambda *a: None)["hi8_t"]
    assert [f for f, _ in plan["kept"]] == [45, 46] and [f["frame"] for f in plan["frames"]] == [30]
    assert plan["supersedes"] == [str(made_on / "repair_record.json")]


# A verdict given on a preview entry the finding no longer has -- a mark on
# its next frame keys its frames apart -- is refused, never passed over.
def test_a_verdict_on_an_entry_no_longer_drawn_is_refused(reviewed):
    one = next(i for i in reviewed["items"] if i["shown"] == 30)
    P.write_hand_rows(reviewed["previews"], one["finding"], one["tape"], 31, [300, 310])
    plan = A.plan_tapes(reviewed["findings"], reviewed["previews"], log=lambda *a: None)["hi8_t"]
    assert [(f, finding) for f, finding, why in plan["refused"] if "no longer has" in why] == [(None, one["finding"])]
    assert A.run(reviewed["findings"], reviewed["previews"], reviewed["work"], log=lambda *a: None) == 1
    assert not Path(reviewed["work"], "hi8_t").exists()
    assert A.frame_of_key("x  00:00:01  line (2 frame(s)) f46") == 46 and A.frame_of_key("x  line") is None


# A run stopped while writing, its frames to repair changed since: every
# frame made for it is put back as captured before it is begun again.
def test_frames_written_by_a_run_stopped_are_put_back_when_the_plan_changes(reviewed, monkeypatch):
    dv, work = reviewed["dv"], reviewed["work"]
    real = A.write_repairs
    monkeypatch.setattr(A, "write_repairs", write_one_then_stop)
    with pytest.raises(KeyboardInterrupt):
        A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None)
    t = A.Tape(work, "hi8_t")
    assert t.stage == "rendered" and frame(t.copy, 30) != frame(dv, 30)
    monkeypatch.setattr(A, "write_repairs", real)
    one = next(i for i in reviewed["items"] if i["shown"] == 30)
    P.write_review(reviewed["previews"], one["key"], one["tape"], "", "", one["fill_id"])     # taken back
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    assert t.stage == "verified" and frame(t.copy, 30) == frame(dv, 30)
    assert [f["frame"] for f in json.loads(Path(t.artifacts, A.RECORD).read_text())["frames"]] == [45, 46]


# The copy back is taken only whole: the repaired DV frame for frame, and
# every file of its artifacts folder -- the record alone is not enough to
# verify or back out by.
def test_a_copy_back_without_its_whole_artifacts_is_not_taken(reviewed):
    work, capture = reviewed["work"], reviewed["capture"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    shutil.copy2(t.copy, capture)
    (capture / t.state["artifacts"]).mkdir()
    shutil.copy2(Path(t.artifacts, A.RECORD), capture / t.state["artifacts"])
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "verified" and Path(t.copy).exists()
    assert any("is not this repair's, whole" in x for x in said)
    shutil.copytree(t.artifacts, capture / t.state["artifacts"], dirs_exist_ok=True)
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    assert A.Tape(work, "hi8_t").stage == "returned" and not Path(t.copy).exists() and not Path(t.artifacts).exists()


def judge_again(reviewed, shown, verdict):
    """The verdict on the entry of frame `shown`, as the previews hold it now, given again."""
    i = next(i for i in json.loads(Path(reviewed["previews"], "items.json").read_text()) if i["shown"] == shown)
    P.write_review(reviewed["previews"], i["key"], i["tape"], verdict, "", i["fill_id"])


# A capture named for an earlier repair is replaced by its copy back, and is
# no longer the capture its verdicts were given on: the copy is checked
# frame for frame without the plan made again -- a bad copy refused, and the
# repair kept in the work folder while a verdict differs from the one it was
# made on -- and backout gives back the capture as it was.
@pytest.mark.parametrize("reviewed", [{"name": "hi8_t_repaired.dv"}], indirect=True)
def test_a_copy_back_over_its_capture_is_checked_without_the_plan(reviewed):
    dv, work, capture = reviewed["dv"], reviewed["work"], reviewed["capture"]
    captured = digest(dv)
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    assert t.stage == "verified" and t.state["out"] == dv.name
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert any("waiting to be copied back" in x for x in said) and digest(dv) == captured
    shutil.copytree(t.artifacts, capture / t.state["artifacts"])
    data = bytearray(Path(t.copy).read_bytes())
    data[10 * A.FRAME_BYTES + 6000] ^= 0xFF                              # a frame not repaired, changed
    dv.write_bytes(bytes(data))
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "verified" and any("is not the repaired file" in x for x in said)
    shutil.copy2(t.copy, capture)
    judge_again(reviewed, 30, "field")
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert A.Tape(work, "hi8_t").stage == "verified" and Path(t.copy).exists() and Path(t.artifacts).exists()
    assert any("1 verdict(s) are not those it was made on" in x for x in said)
    assert any(x.endswith(": repaired from the neighbouring frames, now from the other field") for x in said)
    record_dir = str(capture / t.state["artifacts"])
    assert shlex.split(said[-1])[2:] == ["backout", "--dv", str(dv), "--record", record_dir]
    judge_again(reviewed, 30, "frames")
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "returned" and not Path(t.copy).exists() and not Path(t.artifacts).exists()
    assert not any("REFUSED" in x for x in said) and any(x.startswith("Every tape is done") for x in said)
    assert A.verify_command(str(dv), record_dir, log=lambda *a: None) == 0
    assert A.backout(str(dv), record_dir, log=lambda *a: None) == 0 and digest(dv) == captured


# A repair can leave every frame's bytes as captured: copied back over its
# capture, it changes no more than the capture's identity, and is taken.
@pytest.mark.parametrize("reviewed", [{"name": "hi8_t_repaired.dv", "still": True}], indirect=True)
def test_a_copy_back_over_its_capture_of_unchanged_bytes_is_taken(reviewed):
    work, capture = reviewed["work"], reviewed["capture"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    done = A.frames_done(t)
    assert t.stage == "verified" and done and all(r["repaired_sha256"] == r["original_sha256"] for r in done.values())
    shutil.copy2(t.copy, capture)
    shutil.copytree(t.artifacts, capture / t.state["artifacts"])
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "returned" and not Path(t.copy).exists()
    assert not any("REFUSED" in x for x in said) and any(x.startswith("Every tape is done") for x in said)


# Verdicts changed once the repair is over its capture -- one taken back,
# its sidecar's copy back stopped at the record: backed out as told, from
# the work folder's whole record, the capture is planned again as any
# other -- its previews built again, its identity no longer the one they
# were drawn from -- and repaired as the verdicts say now.
@pytest.mark.parametrize("reviewed", [{"name": "hi8_t_repaired.dv"}], indirect=True)
def test_verdicts_changed_over_its_capture_are_repaired_again_once_backed_out(reviewed):
    dv, work, capture = reviewed["dv"], reviewed["work"], reviewed["capture"]
    captured = digest(dv)
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    shutil.copy2(t.copy, capture)
    (capture / t.state["artifacts"]).mkdir()
    shutil.copy2(Path(t.artifacts, A.RECORD), capture / t.state["artifacts"])
    judge_again(reviewed, 30, "")
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert any(x.endswith(": repaired from the neighbouring frames, now no verdict to repair") for x in said)
    backout = shlex.split(said[-1])[2:]
    assert backout == ["backout", "--dv", str(dv), "--record", t.artifacts]
    assert A.main(backout) == 0 and digest(dv) == captured
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert any("build the previews again" in x for x in said) and not any("verdict(s) are not those" in x for x in said)
    assert P.build(reviewed["findings"], reviewed["previews"], log=lambda *a: None) == 0
    for i in json.loads(Path(reviewed["previews"], "items.json").read_text()):
        if i["shown"] != 30:
            P.write_review(reviewed["previews"], i["key"], i["tape"], "frames", "", i["fill_id"])
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0, "\n".join(said)
    t = A.Tape(work, "hi8_t")
    assert t.stage == "verified" and sorted(A.frames_done(t)) == [45, 46]


# A copy back over its capture stopped part way, its sidecar not copied,
# and every verdict then taken back: nothing is dropped from the work
# folder -- its copy the only one of the repair, its sidecar the only one of
# the frames as captured -- until the steps given put the capture back
# whole as captured.
@pytest.mark.parametrize("reviewed", [{"name": "hi8_t_repaired.dv"}], indirect=True)
def test_a_capture_part_copied_over_keeps_the_work_folder_with_every_verdict_taken_back(reviewed):
    dv, work = reviewed["dv"], reviewed["work"]
    captured = digest(dv)
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    dv.write_bytes(Path(t.copy).read_bytes()[:20 * A.FRAME_BYTES])
    for i in reviewed["items"]:
        P.write_review(reviewed["previews"], i["key"], i["tape"], "", "", i["fill_id"])
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert A.Tape(work, "hi8_t").stage == "verified" and Path(t.copy).exists() and Path(t.artifacts, A.RECORD).exists()
    assert any("cannot be read as the repair or as captured" in x for x in said)
    cp = shlex.split(next(x for x in said if x.startswith("   cp ")))
    shutil.copy2(cp[-2], cp[-1])
    assert A.main(shlex.split(next(x for x in said if " backout " in x))[2:]) == 0 and digest(dv) == captured
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert any("nothing to repair on it any more" in x for x in said) and not Path(t.dir).exists()


# The drive the capture is on not mounted, the repair over the capture and a
# verdict since changed: nothing planned and nothing dropped, the drive
# asked for -- no remounting said of the drive its mount point is on.
@pytest.mark.parametrize("reviewed", [{"name": "hi8_t_repaired.dv"}], indirect=True)
def test_a_capture_on_a_drive_not_mounted_is_asked_for_with_nothing_dropped(reviewed, tmp_path):
    work, capture = reviewed["work"], reviewed["capture"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    shutil.copy2(t.copy, capture)
    shutil.copytree(t.artifacts, capture / t.state["artifacts"])
    judge_again(reviewed, 30, "")
    capture.rename(tmp_path / "unmounted")
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert any(f"{capture}, the capture's folder, is not there" in x for x in said)
    assert not any("sudo mount" in x for x in said)
    assert A.Tape(work, "hi8_t").stage == "verified" and Path(t.copy).exists() and Path(t.artifacts, A.RECORD).exists()
    (tmp_path / "unmounted").rename(capture)
    said.clear()
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 1
    assert any("1 verdict(s) are not those it was made on" in x for x in said)


# An earlier repair made in the capture to be copied keeps a frame from
# being repaired again only while the frame is as it made it: one backed out
# to the capture's is free; one that is neither is not passed over.
def test_an_earlier_repair_holds_only_the_frames_still_as_it_made_them(tmp_path):
    src = tmp_path / "hi8_s_repaired.dv"
    make_dv(src)
    folder = tmp_path / "hi8_s.dv-repair_20260101_000000"
    folder.mkdir()
    now = {n: hashlib.sha256(frame(src, n)).hexdigest() for n in (30, 31, 32)}
    record = {"version": 2, "source": {"path": str(tmp_path / "hi8_s.dv")}, "output": {"name": src.name},
              "frames": [{"frame": 30, "repaired_sha256": now[30], "original_sha256": "a" * 64},
                         {"frame": 31, "repaired_sha256": "b" * 64, "original_sha256": now[31]},
                         {"frame": 32, "repaired_sha256": "c" * 64, "original_sha256": "d" * 64}]}
    (folder / A.RECORD).write_text(json.dumps(record))
    got = A.earlier_on(str(src), A.output_name(str(src)))
    path = str(folder / A.RECORD)
    assert got["protected"] == {30: path} and got["unknown"] == [(32, path)] and got["supersedes"] == []


def write_one_then_stop(t, log=None):
    """write_repairs stopped after writing frame 30 alone."""
    made = A.frames_done(t)[30]
    with open(t.copy, "r+b") as fh:
        fh.seek(30 * A.FRAME_BYTES)
        fh.write(Path(t.artifacts, made["repaired"]).read_bytes())
    raise KeyboardInterrupt


# A verdict on an entry a build has since replaced -- the previews drawn
# again with the frames keyed apart, and the new entries judged -- no longer
# counts: the recovery the refusal asks for goes through the page.
def test_a_verdict_replaced_by_a_rebuild_no_longer_counts(reviewed):
    findings, previews = reviewed["findings"], reviewed["previews"]
    one = next(i for i in reviewed["items"] if i["shown"] == 30)
    P.write_hand_rows(previews, one["finding"], one["tape"], 31, [300, 310])
    assert P.build(findings, previews, log=lambda *a: None) == 0
    for i in json.loads(Path(previews, "items.json").read_text()):
        if i["finding"] == one["finding"]:
            P.write_review(previews, i["key"], i["tape"], "frames", "", i["fill_id"])
    assert one["key"] in P.read_reviews(previews)                       # the old verdict, still kept
    plan = A.plan_tapes(findings, previews, log=lambda *a: None)["hi8_t"]
    assert not plan["refused"] and [f["frame"] for f in plan["frames"]] == [30, 31, 45, 46]


# A tape begun, its every verdict taken back since -- a run stopped while
# writing -- is dropped whole: no copy part repaired is left behind.
def test_a_tape_begun_with_nothing_left_to_repair_is_dropped(reviewed, monkeypatch):
    work = reviewed["work"]
    monkeypatch.setattr(A, "write_repairs", write_one_then_stop)
    with pytest.raises(KeyboardInterrupt):
        A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None)
    assert A.Tape(work, "hi8_t").stage == "rendered"
    for i in reviewed["items"]:
        P.write_review(reviewed["previews"], i["key"], i["tape"], "", "", i["fill_id"])
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert not Path(work, "hi8_t").exists() and any("nothing to repair on it any more" in x for x in said)


# A frame repaired here twice -- the first backed out, the second made --
# is held by the repair it is as now; the first does not call it unknown.
def test_a_frame_repaired_again_is_held_by_the_repair_it_is_as(tmp_path):
    src = tmp_path / "hi8_s_repaired.dv"
    make_dv(src)
    now = hashlib.sha256(frame(src, 30)).hexdigest()
    paths = []
    for stamp, repaired in (("20260101_000000", "b" * 64), ("20260201_000000", now)):
        folder = tmp_path / f"hi8_s.dv-repair_{stamp}"
        folder.mkdir()
        (folder / A.RECORD).write_text(json.dumps({
            "version": 2, "source": {"path": str(tmp_path / "hi8_s.dv")}, "output": {"name": src.name},
            "frames": [{"frame": 30, "repaired_sha256": repaired, "original_sha256": "a" * 64}]}))
        paths.append(str(folder / A.RECORD))
    got = A.earlier_on(str(src), A.output_name(str(src)))
    assert got["protected"] == {30: paths[1]} and got["unknown"] == []


# The previews unreadable -- items.json or reviews.tsv missing, broken, or
# not as the build and the page write them -- refuse the run before
# anything: never read as no verdicts, which would drop a tape under way.
def test_previews_that_cannot_be_read_refuse_the_run(reviewed, monkeypatch):
    work, previews = reviewed["work"], Path(reviewed["previews"])
    monkeypatch.setattr(A, "write_repairs", write_one_then_stop)
    with pytest.raises(KeyboardInterrupt):
        A.run(reviewed["findings"], str(previews), work, log=lambda *a: None)
    items, reviews = (previews / "items.json").read_bytes(), (previews / P.REVIEWS).read_bytes()
    for name, broken in (("items.json", b"{"), ("items.json", b"[]"), ("items.json", None),
                         (P.REVIEWS, b"nothing\n"), (P.REVIEWS, None), (P.REVIEWS, "folder")):
        for path in (previews / "items.json", previews / P.REVIEWS):
            if path.is_dir():
                path.rmdir()
        (previews / "items.json").write_bytes(items)
        (previews / P.REVIEWS).write_bytes(reviews)
        if broken is None:
            (previews / name).unlink()
        elif broken == "folder":
            (previews / name).unlink()
            (previews / name).mkdir()
        else:
            (previews / name).write_bytes(broken)
        with pytest.raises(A.Refused):
            A.run(reviewed["findings"], str(previews), work, log=lambda *a: None)
        assert A.Tape(work, "hi8_t").stage == "rendered"                 # the work under way kept
        assert A.main(["plan", "--previews", str(previews), "--findings", reviewed["findings"]]) == 1


def test_plan_explains_result_and_updates_while_a_finding_is_checked(reviewed, monkeypatch):
    """Progress must arrive during the slow work, not just after the tape."""
    said, plans = [], {}
    heartbeat = threading.Event()
    real = P.repaired_frames

    def log(line):
        said.append(line)
        if "Still checking:" in line and "finding 1/2 at 00:00:01.001" in line:
            heartbeat.set()

    def slow_check(item):
        assert any("Checking tape 1/1: hi8_t" in line for line in said)
        assert heartbeat.wait(2), "no progress while recomputing a repair"
        return real(item)

    monkeypatch.setattr(A.PlanningProgress, "interval", 0.01)
    monkeypatch.setattr(P, "repaired_frames", slow_check)
    checked = A.checked_plans

    def remember(*args):
        plans.update(checked(*args))
        return plans

    monkeypatch.setattr(A, "checked_plans", remember)
    before = digest(reviewed["dv"])
    assert A.plan_command(reviewed["findings"], reviewed["previews"], ["hi8_t"], log=log) == 0
    text = "\n".join(said)
    assert "Repair plan: 3 frame(s) on 1 tape(s)." in text
    assert "0 refusal(s); 0 blocked tape(s)" in text and "READY" in text
    assert "rows " not in text and "levels from the still" not in text
    command = next(line.strip() for line in said if line.startswith("   python3 "))
    assert shlex.split(command)[-6:] == ["--findings", reviewed["findings"], "--previews", reviewed["previews"],
                                        "--tape", "hi8_t"]
    assert "copy back" in text and "artifacts folder" in text
    assert digest(reviewed["dv"]) == before and not Path(reviewed["work"]).exists()

    # The CLI exposes the old diagnostics only on request, with an explanation.
    monkeypatch.setattr(A, "plan_tapes", lambda *args: plans)
    said.clear()
    assert A.plan_command(reviewed["findings"], reviewed["previews"], log=said.append, details=True) == 0
    text = "\n".join(said)
    assert "f30  00:00:01.001" in text and "rows " in text
    assert "it is not a repair-quality score" in text


def test_plan_highlights_combined_repairs_replacements_and_blockers(tmp_path, monkeypatch, capsys):
    source = tmp_path / "tape_repaired.dv"
    source.touch()
    part = {"time": "00:00:01.001", "verdict": "frames", "apart": 1.5}
    plan = {"dv": str(source), "out": source.name, "kept": [], "supersedes": [],
            "refused": [], "frames": [{"frame": 30, "parts": [part, part], "rows": {200}, "overlap": {200}}]}
    plans = {"tape": plan}
    monkeypatch.setattr(A, "plan_tapes", lambda *args: plans)
    assert A.main(["plan"]) == 0
    text = capsys.readouterr().out
    assert "Review combined repairs: 00:00:01.001 (frame 30)" in text
    assert "before copying the DV back" in text
    assert f"replace the source capture itself: {source}" in text
    assert "rows " not in text
    assert A.main(["plan", "--details"]) == 0
    assert "rows 200" in capsys.readouterr().out

    plan["refused"] = [(45, "finding", "its fill changed; review the preview again")]
    assert A.main(["plan"]) == 1
    text = capsys.readouterr().out
    assert "BLOCKED" in text and "1 blocked tape(s)" in text
    assert "REFUSED 00:00:01.502 (frame 45)" in text
    assert "Resolve the refusals before running" in text and "Next: repair one tape" not in text

    plan["frames"], plan["refused"] = [], []
    assert A.main(["plan"]) == 0
    text = capsys.readouterr().out
    assert "NO CHANGES" in text and "Nothing to apply" in text
    assert "preview_repairs.py serve" in text and "Next: repair one tape" not in text


def test_planning_progress_stops_when_a_check_fails():
    progress = A.PlanningProgress(lambda line: None)
    with pytest.raises(RuntimeError):
        with progress:
            raise RuntimeError("capture read failed")
    assert not progress.thread.is_alive()


def test_planning_messages_wait_for_the_whole_heartbeat(monkeypatch):
    heartbeat, release, attempted, completed = (threading.Event() for _ in range(4))
    chunks = []

    def log(line):
        if "Still checking:" in line and not heartbeat.is_set():
            chunks.append("heartbeat starts")
            heartbeat.set()
            assert release.wait(2)
            chunks.append("heartbeat ends")
        elif line == "Checked":
            chunks.append(line)
            completed.set()

    def check(findings, previews, tapes, log, progress, session=None, again=()):
        assert heartbeat.wait(2)

        def finish():
            attempted.set()
            log("Checked")

        worker = threading.Thread(target=finish)
        worker.start()
        try:
            assert attempted.wait(2)
            assert not completed.wait(0.05), "planning output interrupted the heartbeat"
        finally:
            release.set()
            worker.join(2)
        assert not worker.is_alive() and completed.is_set()
        return {}

    monkeypatch.setattr(A.PlanningProgress, "interval", 0.01)
    monkeypatch.setattr(A, "checked_plans", check)
    assert A.plan_tapes("unused", "unused", log=log) == {}
    assert chunks == ["heartbeat starts", "heartbeat ends", "Checked"]


def test_rollback_after_moving_archive_needs_no_original_capture_or_work_folder(reviewed, tmp_path):
    """A future rollback must work from the DV and its retained artifacts alone."""
    before = digest(reviewed["dv"])
    assert A.run(reviewed["findings"], reviewed["previews"], reviewed["work"], log=lambda *a: None) == 0
    tape = A.Tape(reviewed["work"], "hi8_t")
    archive = tmp_path / "relocated archive & été"
    archive.mkdir()
    dv = archive / Path(tape.copy).name
    artifacts = archive / Path(tape.artifacts).name
    shutil.copy2(tape.copy, dv)
    shutil.copytree(tape.artifacts, artifacts)
    # Nothing under any of these old paths is available at rollback time.
    for folder in (reviewed["capture"], Path(reviewed["work"]), Path(reviewed["previews"]),
                   Path(reviewed["findings"])):
        shutil.rmtree(folder)
    assert A.verify_command(str(dv), str(artifacts), log=lambda *a: None) == 0
    assert A.backout(str(dv), str(artifacts), [30], log=lambda *a: None) == 0
    record = json.loads((artifacts / A.RECORD).read_text())
    assert hashlib.sha256(frame(dv, 30)).hexdigest() == record["frames"][0]["original_sha256"]
    assert A.backout(str(dv), str(artifacts), log=lambda *a: None) == 0
    assert digest(dv) == before
    assert A.verify_command(str(dv), str(artifacts), log=lambda *a: None) == 0


def test_the_standalone_toggle_switches_a_repair_this_tool_made(reviewed, tmp_path):
    """dv_repair_toggle.py, kept beside the archived DV, reads the record a
    run leaves and switches between the run's input and its output."""
    assert A.run(reviewed["findings"], reviewed["previews"], reviewed["work"], log=lambda *a: None) == 0
    tape = A.Tape(reviewed["work"], "hi8_t")
    archive = tmp_path / "archive"
    archive.mkdir()
    dv = archive / Path(tape.copy).name
    shutil.copy2(tape.copy, dv)
    shutil.copytree(tape.artifacts, archive / Path(tape.artifacts).name)
    shutil.copy2(HERE / "dv_repair_toggle.py", archive)
    repaired = digest(dv)

    def toggle(*args):
        return subprocess.run([sys.executable, "-I", "dv_repair_toggle.py", *args], cwd=archive,
                              capture_output=True, text=True, timeout=60)
    got = toggle("toggle", dv.name, "--yes")
    assert got.returncode == 0 and "is ORIGINAL" in got.stdout, got.stderr
    assert digest(dv) == digest(reviewed["dv"])
    got = toggle("verify", dv.name)
    assert got.returncode == 0 and "the file is hi8_t.dv, byte for byte" in got.stdout
    got = toggle("toggle", dv.name, "--yes")
    assert got.returncode == 0 and digest(dv) == repaired
    assert A.verify_command(str(dv), str(archive / Path(tape.artifacts).name), log=lambda *a: None) == 0


@pytest.mark.parametrize("source_name, failure", [
    ("capture & été's.dv", None),            # the input kept beside the repair
    ("capture_repaired.dv", None),           # copy-back replaced it: recreated first
    ("capture_repaired.dv", "backout"),      # a frame kept as captured is missing
    ("capture_repaired.dv", "copy"),         # the repaired DV is not where `archive` says
])
def test_archive_comparison_keeps_input_and_repair_distinct(tmp_path, monkeypatch, source_name, failure):
    # The README's block is run as written -- no set -e -- since that is how
    # it is pasted: each step must itself stop the comparison on failure.
    repo = tmp_path / "repo"
    monkeypatch.setattr(A, "HERE", str(repo / "capture" / "QualityChecks" / "Dropouts"))
    monkeypatch.chdir(repo.parent)
    repo.mkdir()
    monkeypatch.chdir(repo)
    calls = tmp_path / "calls"
    calls.mkdir()
    (repo / "compare").mkdir()
    for stub, status in ((repo / "compare" / "dual_compare.sh", 0),
                         (tmp_path / "bin" / "python3", 1 if failure == "backout" else 0)):
        stub.parent.mkdir(exist_ok=True)
        stub.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > "$CALLS/{stub.name}"\nexit {status}\n')
        stub.chmod(0o755)
    tape = A.Tape(str(tmp_path / "work"), "tape")
    archive = tmp_path / "archive & été's"
    archive.mkdir()
    tape.state = {"source": {"path": str(archive / source_name)}, "out": "capture_repaired.dv",
                  "artifacts": "artifacts"}
    Path(tape.artifacts).mkdir(parents=True)
    record = {"source": {"path": tape.state["source"]["path"], "sha256": "input"},
              "output": {"name": tape.state["out"]}, "frames": [], "repaired_at": "today", "tool": "test"}
    A.write_readme(tape, record)
    readme = Path(tape.artifacts, "README.md").read_text()
    block = readme.split("```bash\n", 1)[1].split("\n```", 1)[0]
    output = archive / tape.state["out"]
    if failure != "copy":
        output.write_bytes(b"repaired")
    replaced = source_name == tape.state["out"]
    if not replaced:
        (archive / source_name).touch()
        assert "The working DV is not needed." in readme
    # The archive's copy of the record: what the recreation must leave alone.
    record_there = archive / os.path.basename(tape.artifacts)
    shutil.copytree(tape.artifacts, record_there)
    scratch = tmp_path / "scratch & été's"
    scratch.mkdir()
    script = (block.replace("archive=/path/to/current/archive", 'archive=$1')
              .replace("scratch=/path/to/scratch", 'scratch=$2'))
    run = subprocess.run(["bash", "-c", script, "readme", str(archive), str(scratch)],
                         env={**os.environ, "PATH": f"{tmp_path / 'bin'}:{os.environ['PATH']}",
                              "CALLS": str(calls)}, capture_output=True)
    compared = (calls / "dual_compare.sh").read_text().splitlines()[-2:] \
        if (calls / "dual_compare.sh").exists() else None
    if failure:
        assert run.returncode != 0
        assert compared is None                              # nothing compared after a failed step
        assert (calls / "python3").exists() == (failure == "backout")
    elif replaced:
        recreated = scratch / "input.dv"
        assert recreated.read_bytes() == b"repaired"        # the archived repair, for backout to undo
        assert (scratch / record_there.name / "README.md").is_file()
        assert (calls / "python3").read_text().splitlines()[1:] == [
            "backout", "--dv", str(recreated), "--record", str(scratch / record_there.name)]
        assert compared == [str(recreated), str(output)]
    else:
        assert not (calls / "python3").exists()
        assert compared == [str(archive / source_name), str(output)]
    assert sorted(p.name for p in record_there.iterdir()) == ["README.md"]
    assert not Path(tape.copy).exists()

@pytest.mark.parametrize("stopped", ["before deleting", "while deleting"])
def test_a_run_stopped_while_freeing_the_work_folder_finishes_next_time(reviewed, monkeypatch, stopped):
    work = reviewed["work"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    shutil.copy2(t.copy, reviewed["capture"])
    shutil.copytree(t.artifacts, reviewed["capture"] / t.state["artifacts"])

    def interrupt(*args, **kwargs):
        raise KeyboardInterrupt
    with monkeypatch.context() as m:
        m.setattr(A, "clean_up", interrupt) if stopped == "before deleting" else m.setattr(A.shutil, "rmtree", interrupt)
        with pytest.raises(KeyboardInterrupt):
            A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None)
    t = A.Tape(work, "hi8_t")
    assert t.stage == "returned" and os.path.isdir(t.artifacts)          # checked, but not all deleted
    assert os.path.exists(t.copy) == (stopped == "before deleting")
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=said.append) == 0
    assert not os.path.exists(t.copy) and not os.path.exists(t.artifacts)
    assert any("the rest of its copy and sidecar folder deleted" in x for x in said)
    assert any(x.startswith("Every tape is done") for x in said)
    # The archive's copies are untouched, and still undo the repair.
    assert A.verify_command(str(reviewed["capture"] / t.state["out"]),
                            str(reviewed["capture"] / t.state["artifacts"]), log=lambda *a: None) == 0


def test_a_tape_named_done_says_how_to_go_on_with_the_others(reviewed, monkeypatch):
    work = reviewed["work"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    shutil.copy2(t.copy, reviewed["capture"])
    shutil.copytree(t.artifacts, reviewed["capture"] / t.state["artifacts"])
    # Another tape with previews, not begun.
    prepared = A.P.prepared
    monkeypatch.setattr(A.P, "prepared", lambda *a, **k: (prepared(*a, **k)[0] + [{"tape": "hi8_other"}],
                                                          prepared(*a, **k)[1]))
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, tapes=["hi8_t"], log=said.append) == 0
    assert A.Tape(work, "hi8_t").stage == "returned" and A.Tape(work, "hi8_other").stage == ""
    assert "Every tape is done." not in said
    go_on = said[said.index("Done: hi8_t. To go on with the other tapes:") + 1]
    assert shlex.split(go_on)[2:] == ["run", "--work", work, "--findings", os.path.abspath(reviewed["findings"]),
                                      "--previews", reviewed["previews"]]


def test_a_verified_tape_resumed_prints_the_steps_with_this_runs_options(reviewed, tmp_path):
    work = reviewed["work"]
    assert A.run(reviewed["findings"], reviewed["previews"], work, log=lambda *a: None) == 0
    t = A.Tape(work, "hi8_t")
    assert t.stage == "verified"
    # A tape verified before its options were kept, resumed with a copy-back folder given.
    t.state = {k: v for k, v in t.state.items() if k not in ("findings", "to")}
    t.save()
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    said = []
    assert A.run(reviewed["findings"], reviewed["previews"], work, to=str(elsewhere), log=said.append) == 0
    t = A.Tape(work, "hi8_t")
    assert t.state["to"] == str(elsewhere) and t.state["findings"] == os.path.abspath(reviewed["findings"])
    assert any(f"waiting to be copied back to {elsewhere}" in line for line in said)
    assert f"2. Copy BOTH to {elsewhere}:" in said and not any("sudo mount" in x for x in said)
    copies = [shlex.split(line) for line in said if line.startswith("   cp ")]
    assert [c[-1] for c in copies] == [f"{elsewhere}/", f"{elsewhere}/"]
    verify = shlex.split(said[said.index("3. Verify the archived copy:") + 1])
    assert verify[2:] == ["run", "--work", work, "--findings", os.path.abspath(reviewed["findings"]),
                          "--previews", reviewed["previews"], "--to", str(elsewhere), "--tape", "hi8_t"]


def test_a_copy_back_folder_given_is_where_the_steps_copy_to_and_check_from(tmp_path):
    tape = A.Tape(str(tmp_path / "work"), "hi8_t")
    elsewhere = tmp_path / "elsewhere"
    tape.state = {"source": {"path": str(tmp_path / "capture" / "hi8_t.dv")}, "out": "hi8_t_repaired.dv",
                  "artifacts": "hi8_t.dv-repair_x", "previews": A.DEFAULT_PREVIEWS, "findings": A.DEFAULT_FINDINGS,
                  "to": str(elsewhere)}
    steps = A.archive_steps(tape, 1)
    assert f"{elsewhere} is not there now: its drive not mounted?" in steps[0]
    assert not any("sudo mount" in line for line in steps)
    copies = [shlex.split(line) for line in steps if line.startswith("   cp ")]
    assert [c[-1] for c in copies] == [f"{elsewhere}/", f"{elsewhere}/"]
    verify = shlex.split(steps[steps.index("2. Verify the archived copy:") + 1])
    assert verify[2:] == ["run", "--work", str(tmp_path / "work"), "--to", str(elsewhere), "--tape", "hi8_t"]


def mount_point(path) -> str:
    path = os.path.realpath(path)
    while not os.path.ismount(path):
        path = os.path.dirname(path)
    return path


# The drive remounted for a copy is the one holding the folder copied to,
# when it is kept read-only ("ro" in fstab): none for a drive kept writable
# ("errors=remount-ro" is not "ro"), and none for a folder not there -- its
# drive not mounted, the mount point is on another drive.
def test_remounting_names_only_a_drive_there_and_kept_read_only(tmp_path, monkeypatch):
    folder = tmp_path / "archive"
    folder.mkdir()
    drive, fstab = mount_point(folder), tmp_path / "fstab"
    monkeypatch.setattr(A, "FSTAB", str(fstab))
    fstab.write_text(f"# UUID=y {drive} ext4 ro 0 1\nUUID=x {drive} ext4 errors=remount-ro 0 1\n")
    assert A.read_only_drive(str(folder)) is None and A.remounted(str(folder), ["   cp"]) == ["   cp"]
    fstab.write_text(f"UUID=x {drive}\text4\tro,errors=remount-ro\t0\t1\n")
    assert A.read_only_drive(str(folder)) == drive
    assert A.remounted(str(folder), ["   cp"]) == [
        f"   sudo mount -o remount,rw {drive}", "   cp", f"   sudo mount -o remount,ro {drive}"]
    assert A.read_only_drive(str(folder / "Videos")) is None
    tape = A.Tape(str(tmp_path / "work"), "hi8_t")
    tape.state = {"source": {"path": str(folder / "hi8_t.dv")}, "out": "hi8_t_repaired.dv",
                  "artifacts": "hi8_t.dv-repair_x", "previews": A.DEFAULT_PREVIEWS, "findings": A.DEFAULT_FINDINGS}
    steps = A.archive_steps(tape, 1)
    assert steps[:2] == ["1. Copy BOTH back beside the capture -- mount the drive read-write first:",
                         f"   sudo mount -o remount,rw {drive}"]
    assert steps[4] == f"   sudo mount -o remount,ro {drive}"


def test_printed_comparison_needs_no_compare_directory(tmp_path, monkeypatch):
    # The printed command names no --compare-dir and is --aligned, so it must
    # run where no comparisons folder exists and write nothing there itself:
    # dual_compare.sh makes the folder only if the user saves where they stopped.
    tape = A.Tape(str(tmp_path / "repair work & été"), "hi8_t")
    tape.state = {"source": {"path": str(tmp_path / "missing original.dv")}, "out": "repaired.dv"}
    # The comparator is named relative to the current folder, so the command
    # runs from the folder it was printed in.
    monkeypatch.chdir(tmp_path)
    command = shlex.split(A.comparison_command(tape, [{"frame": 30}]))
    assert "--compare-dir" not in command
    # Setup stops at the missing input, before any playback/probing. The shims
    # satisfy discovery on machines without GUI tools and must never be run.
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name in ("mpv", "socat", "xdg-open", "ffprobe"):
        shim = bin_dir / name
        shim.write_text("#!/bin/sh\nexit 99\n")
        shim.chmod(0o755)
    monkeypatch.setenv("PATH", str(bin_dir) + os.pathsep + os.environ["PATH"])
    root = tmp_path / "preservation & été"
    monkeypatch.setenv("VIDEO_PRESERVATION_ROOT", str(root))
    temporary = tmp_path / "tmp"
    temporary.mkdir()
    monkeypatch.setenv("TMPDIR", str(temporary))
    assert not root.exists()
    result = subprocess.run(command, text=True, capture_output=True)
    assert not root.exists()
    assert not any(temporary.iterdir())
    assert "Compare directory not found:" not in result.stdout
    assert f"[ERROR] File not found: {tape.state['source']['path']}" in result.stdout


def test_missed_neighbour_is_marked_reviewed_added_to_verified_copy_and_reversible(reviewed, monkeypatch):
    from PIL import Image
    import numpy as np
    dv, findings, previews, work = reviewed["dv"], reviewed["findings"], reviewed["previews"], reviewed["work"]
    make_dv(dv, adjacent=True)                           # damage on f29; detector lists f30 only
    before = digest(dv)
    assert P.build(findings, previews, log=lambda *a: None) == 0
    items = json.loads(Path(previews, "items.json").read_text())
    for item in items:
        P.write_review(previews, item["key"], item["tape"], "frames", "", item["fill_id"])
    assert A.run(findings, previews, work, log=lambda *a: None) == 0
    tape = A.Tape(work, "hi8_t")
    verified_before = digest(tape.copy)
    assert tape.stage == "verified" and 29 not in tape.state["written_frames"]
    server = P.serve(previews)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    key = items[0]["key"]
    def get(frame, key=key):
        return json.loads(urllib.request.urlopen(base + "/api/context?" +
                                                urllib.parse.urlencode({"key": key, "frame": frame})).read())
    def mark(**body):
        request = urllib.request.Request(base + "/api/rows", json.dumps(dict(key=key, context=True, **body)).encode(),
                                         {"Content-Type": "application/json"})
        return json.loads(urllib.request.urlopen(request).read())
    try:
        picture = get(29)
        assert picture["frame"] == 29 and picture["total"] == 60 and str(dv) not in str(picture)
        decoded = np.asarray(Image.open(io.BytesIO(P.base64.b64decode(picture["image"].split(",", 1)[1]))))
        assert np.array_equal(decoded, P.cu.rgb_frames(str(dv), 29, 1)[0])
        assert float(decoded[240:245].mean()) > 230
        for outside in (-1, 60):
            with pytest.raises(urllib.error.HTTPError):
                get(outside)
        with pytest.raises(urllib.error.HTTPError):
            mark(frame=29, rows=[238, 246], capture="stale capture")
        assert mark(frame=29, rows=[246, 238], capture=picture["capture"])["rows"] == [[238, 246]]
        assert get(29)["rows"] == [[238, 246]] and get(28)["rows"] == []
        assert digest(dv) == before and digest(tape.copy) == verified_before
        with monkeypatch.context() as patch:
            patch.setattr(P.cu, "rgb_frames", lambda *args: [None])
            with pytest.raises(urllib.error.HTTPError):
                get(28)
            with pytest.raises(urllib.error.HTTPError):
                mark(frame=28, rows=[10, 20], capture=picture["capture"])
        assert P.read_hand_rows(previews) == {P.manual_key("hi8_t", 29): {29: [[238, 246]]}}
    finally:
        server.shutdown()
        server.server_close()
        thread.join()
    # The detector still lists no f29, but rebuilding creates reviewable repairs from the mark.
    assert P.build(findings, previews, log=lambda *a: None) == 0
    items = json.loads(Path(previews, "items.json").read_text())
    manual = [i for i in items if i.get("manual")]
    assert any(i["shown"] == 29 for i in manual)
    assert all(not P.verdict_on(P.read_reviews(previews), i) for i in manual)
    assert 29 not in [f["frame"] for f in A.plan_tapes(findings, previews, log=lambda *a: None)["hi8_t"]["frames"]]
    for item in items:
        P.write_review(previews, item["key"], item["tape"], "frames", "", item["fill_id"])
    assert A.run(findings, previews, work, log=lambda *a: None) == 0
    tape = A.Tape(work, "hi8_t")
    assert tape.stage == "verified" and 29 in tape.state["written_frames"]
    assert A.same_but_video(frame(dv, 29), frame(tape.copy, 29))
    assert frame(tape.copy, 29) != frame(dv, 29) and digest(dv) == before
    assert A.backout(tape.copy, tape.artifacts, log=lambda *a: None) == 0
    assert digest(tape.copy) == before
