"""Tests for dv_repair_toggle.py: a repaired DV switched between its repairs
and the frames as captured, in place, from its sidecar folder alone -- and
nothing written wherever a frame, the sidecar or the drive is not as it
should be."""
import errno
import gzip
import hashlib
import importlib.util
import io
import json
import os
import random
import shlex
import shutil
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
spec = importlib.util.spec_from_file_location("dv_repair_toggle", HERE / "dv_repair_toggle.py")
T = importlib.util.module_from_spec(spec)
spec.loader.exec_module(T)

FB = 120000


def sha(data):
    return hashlib.sha256(data).hexdigest()


def make_archive(folder, name="hi8_t", repaired=(3, 7), total=10, when="20260101_000000", unchanged=()):
    """A capture of `total` frames, its repaired file -- the frames
    `repaired` changed in their middle bytes, those `unchanged` recorded but
    left as captured -- and the sidecar folder an apply_repairs.py run
    leaves beside them."""
    rng = random.Random(name)
    data = [rng.randbytes(FB) for _ in range(total)]
    capture = folder / f"{name}.dv"
    capture.write_bytes(b"".join(data))
    rep = list(data)
    for f in repaired:
        frame = bytearray(data[f])
        frame[1000:60000] = rng.randbytes(59000)
        rep[f] = bytes(frame)
    dv = folder / f"{name}_repaired.dv"
    dv.write_bytes(b"".join(rep))
    os.utime(dv, ns=(capture.stat().st_atime_ns, capture.stat().st_mtime_ns - 10**12))
    sidecar = folder / f"{name}.dv.dv-repair_{when}"
    (sidecar / "original").mkdir(parents=True)
    (sidecar / "repaired").mkdir()
    frames = []
    for f in sorted({*repaired, *unchanged}):
        (sidecar / "original" / f"f{f:07d}.dv").write_bytes(data[f])
        (sidecar / "repaired" / f"f{f:07d}.dv").write_bytes(rep[f])
        frames.append({"frame": f, "time": "00:00:00.100", "how": "from the neighbouring frames",
                       "original": f"original/f{f:07d}.dv", "repaired": f"repaired/f{f:07d}.dv",
                       "original_sha256": sha(data[f]), "repaired_sha256": sha(rep[f])})
    with gzip.open(sidecar / "source_frames.sha256.gz", "wt", encoding="ascii") as fh:
        fh.write("".join(sha(d) + "\n" for d in data))
    record = {"version": 2, "repaired_at": f"{when[:4]}-{when[4:6]}-{when[6:8]}T00:00:00+00:00", "frame_bytes": FB,
              "source": {"path": str(capture), "sha256": sha(b"".join(data)), "frames": total},
              "output": {"name": dv.name, "sha256": sha(b"".join(rep)), "size": total * FB},
              "source_frames_sha256": "source_frames.sha256.gz", "supersedes": [], "frames": frames}
    (sidecar / "repair_record.json").write_text(json.dumps(record))
    return SimpleNamespace(capture=capture, dv=dv, sidecar=sidecar, data=data, rep=rep, record=record)


def put(path, n, data):
    with open(path, "r+b") as fh:
        fh.seek(n * FB)
        fh.write(data)


def logged(a):
    path = a.sidecar / "backout.json"
    return [(e["to"], e["frames"], e["finished"]) for e in json.loads(path.read_text())] if path.exists() else []


def test_toggle_puts_the_capture_back_and_the_repairs_again(tmp_path):
    a = make_archive(tmp_path)
    mtime = a.dv.stat().st_mtime_ns
    said = []
    assert T.switch(str(a.dv), None, None, yes=True, log=said.append) == 0
    assert a.dv.read_bytes() == a.capture.read_bytes()
    assert a.dv.stat().st_mtime_ns == mtime                         # the file's time kept
    assert any("is ORIGINAL" in x for x in said) and any("hi8_t.dv's frames" in x for x in said)
    assert T.switch(str(a.dv), None, None, yes=True, log=said.append) == 0
    assert a.dv.read_bytes() == b"".join(a.rep) and a.dv.stat().st_mtime_ns == mtime
    assert logged(a) == [("original", [3, 7], True), ("repaired", [3, 7], True)]
    said.clear()
    assert T.switch(str(a.dv), None, "repaired", yes=True, log=said.append) == 0
    assert "nothing to write" in said[-1] and len(logged(a)) == 2
    said.clear()
    assert T.status([str(tmp_path)], log=said.append) == 0
    assert said[0] == "hi8_t_repaired.dv: REPAIRED -- all 2 recorded frame(s) as repaired"


def test_verify_tells_the_capture_from_the_repair_and_names_a_frame_changed(tmp_path):
    a = make_archive(tmp_path)
    said = []
    assert T.verify(str(a.dv), None, log=said.append) == 0
    assert said[-1].startswith("REPAIRED") and "byte for byte" in said[-1]
    assert T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None) == 0
    assert T.verify(str(a.dv), None, log=said.append) == 0
    assert said[-1].startswith("ORIGINAL") and "the file is hi8_t.dv, byte for byte" in said[-1]
    put(a.dv, 7, a.rep[7])
    assert T.verify(str(a.dv), None, log=said.append) == 0 and said[-1].startswith("MIXED")
    put(a.dv, 5, b"\0" * 10)                                         # a frame no repair touched
    assert T.verify(str(a.dv), None, log=said.append) == 1 and said[-1].endswith(": 5")


def test_a_frame_neither_as_captured_nor_repaired_stops_every_write(tmp_path):
    a = make_archive(tmp_path)
    put(a.dv, 7, a.rep[7][:500] + bytes([a.rep[7][500] ^ 1]) + a.rep[7][501:])
    before = a.dv.read_bytes()
    with pytest.raises(T.Refused, match=r"neither as captured nor as repaired \(7\): nothing written"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    assert a.dv.read_bytes() == before and not logged(a)
    said = []
    assert T.status([str(a.dv)], log=said.append) == 1 and said[0].startswith("hi8_t_repaired.dv: UNKNOWN")


@pytest.mark.parametrize("to", ["original", "repaired"])
def test_a_frame_cut_off_mid_write_is_finished_either_way(tmp_path, to):
    a = make_archive(tmp_path)
    # Frame 3 starts 64 bytes into a disk sector, so its sectors end at 448, 960, ...
    cut = 448 + 512 * 50
    put(a.dv, 3, a.data[3][:cut] + a.rep[3][cut:])
    said = []
    assert T.status([str(a.dv)], log=said.append) == 0
    assert said[0] == "hi8_t_repaired.dv: MIXED -- 1 as repaired (7); 1 part written (a switch cut off) (3)"
    with pytest.raises(T.Refused, match="say which to make it"):
        T.switch(str(a.dv), None, None, yes=True, log=lambda *x: None)
    assert T.switch(str(a.dv), None, to, yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == (a.capture.read_bytes() if to == "original" else b"".join(a.rep))


@pytest.mark.parametrize("damage", ["cut inside a sector", "a sector from neither"])
def test_a_frame_mixed_otherwise_is_not_taken_for_a_write_cut_off(tmp_path, damage):
    a = make_archive(tmp_path)
    cut = 448 + 512 * 50
    if damage == "cut inside a sector":
        frame = a.data[3][:cut + 100] + a.rep[3][cut + 100:]
    else:
        frame = a.data[3][:cut] + bytes(512) + a.rep[3][cut + 512:]
    put(a.dv, 3, frame)
    with pytest.raises(T.Refused, match=r"neither .* \(3\)"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)


def test_a_file_of_another_size_is_not_the_one_repaired(tmp_path):
    a = make_archive(tmp_path)
    with open(a.dv, "ab") as fh:
        fh.write(b"\0")
    with pytest.raises(T.Refused, match=f"is {10 * FB + 1} bytes; the repaired file was {10 * FB}"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    said = []
    assert T.status([str(a.dv)], log=said.append) == 1 and "[ERROR]" in said[0]


def test_a_kept_frame_not_as_recorded_writes_nothing(tmp_path):
    a = make_archive(tmp_path)
    kept = a.sidecar / "original" / "f0000007.dv"
    kept.write_bytes(b"\1" + kept.read_bytes()[1:])
    before = a.dv.read_bytes()
    with pytest.raises(T.Refused, match="f0000007.dv is not frame 7 as captured"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    assert a.dv.read_bytes() == before


@pytest.mark.skipif(os.geteuid() == 0, reason="root writes a read-only file")
def test_a_file_that_cannot_be_written_is_left_alone(tmp_path):
    a = make_archive(tmp_path)
    a.dv.chmod(0o444)
    try:
        with pytest.raises(T.Refused, match="cannot be written .*nothing written"):
            T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    finally:
        a.dv.chmod(0o644)
    assert a.dv.read_bytes() == b"".join(a.rep)


def test_a_read_only_drive_is_named_with_how_to_remount_it(tmp_path, monkeypatch):
    a = make_archive(tmp_path)
    real_open = os.open

    def read_only(path, flags, *args, **kwargs):
        if flags & os.O_RDWR:
            raise OSError(errno.EROFS, os.strerror(errno.EROFS), path)
        return real_open(path, flags, *args, **kwargs)
    monkeypatch.setattr(T.os, "open", read_only)
    with pytest.raises(T.Refused) as got:
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    mp = T.mount_point(str(a.dv))
    assert f"sudo mount -o remount,rw {mp}" in str(got.value) and f"sudo mount -o remount,ro {mp}" in str(got.value)
    monkeypatch.undo()
    assert a.dv.read_bytes() == b"".join(a.rep) and not logged(a)


def test_only_y_or_n_answers_the_question(tmp_path, monkeypatch, capsys):
    a = make_archive(tmp_path)
    monkeypatch.setattr(sys, "stdin", io.StringIO("yes\n\nn\n"))
    assert T.switch(str(a.dv), None, "original", log=lambda *x: None) == 3
    assert capsys.readouterr().out.count("Answer y or n.") == 2
    assert a.dv.read_bytes() == b"".join(a.rep)
    monkeypatch.setattr(sys, "stdin", io.StringIO(""))
    with pytest.raises(T.Refused, match="input closed"):
        T.switch(str(a.dv), None, "original", log=lambda *x: None)
    assert a.dv.read_bytes() == b"".join(a.rep)
    monkeypatch.setattr(sys, "stdin", io.StringIO("Y\n"))
    assert T.switch(str(a.dv), None, "original", log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.capture.read_bytes()


@pytest.mark.parametrize("where", ["inside the first frame", "between frames", "reading back"])
def test_ctrl_c_part_way_keeps_the_time_and_names_the_command_that_finishes(tmp_path, monkeypatch, capsys, where):
    # Run again, `toggle` would refuse a MIXED file, or switch a finished one back.
    a = make_archive(tmp_path)
    mtime = a.dv.stat().st_mtime_ns
    real_write, real_from_disk, writes, reads = T.write_at, T.from_disk, [], []

    def write_at(fd, data, offset):
        writes.append(offset)
        if where == "inside the first frame":
            real_write(fd, data[:448 + 512 * 50], offset)       # whole sectors, as a disk writes them
            raise KeyboardInterrupt
        if where == "between frames" and len(writes) == 2:
            raise KeyboardInterrupt
        real_write(fd, data, offset)

    def from_disk(fd):
        reads.append(fd)
        if where == "reading back" and len(reads) == 2:
            raise KeyboardInterrupt
        real_from_disk(fd)
    monkeypatch.setattr(T, "write_at", write_at)
    monkeypatch.setattr(T, "from_disk", from_disk)
    assert T.main(["toggle", str(a.dv), "--yes"]) == 130
    finish = shlex.split(next(x for x in capsys.readouterr().err.splitlines() if "python3" in x))
    assert finish[2:] == ["original", str(a.dv)]
    assert a.dv.stat().st_mtime_ns == mtime
    assert logged(a) == {"inside the first frame": [("original", [3], False)],
                         "between frames": [("original", [3, 7], False)],
                         "reading back": [("original", [3, 7], True)]}[where]
    monkeypatch.undo()
    assert T.main([*finish[2:], "--yes"]) == 0
    assert a.dv.read_bytes() == a.capture.read_bytes() and a.dv.stat().st_mtime_ns == mtime


def test_ctrl_c_before_writing_says_nothing_was_written(tmp_path, monkeypatch, capsys):
    a = make_archive(tmp_path)

    class CtrlC(io.StringIO):
        def readline(self, *args):
            raise KeyboardInterrupt
    monkeypatch.setattr(sys, "stdin", CtrlC())
    assert T.main(["toggle", str(a.dv)]) == 130
    assert capsys.readouterr().err.strip() == "Stopped: nothing written."
    assert a.dv.read_bytes() == b"".join(a.rep) and not logged(a)


def test_a_frame_the_repair_left_unchanged_decides_nothing(tmp_path):
    a = make_archive(tmp_path, unchanged=(5,))
    said = []
    assert T.status([str(a.dv)], log=said.append) == 0
    assert said[0] == ("hi8_t_repaired.dv: REPAIRED -- all 3 recorded frame(s) as repaired; "
                       "the repair left 1 of them unchanged (5)")
    assert T.switch(str(a.dv), None, None, yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.capture.read_bytes() and logged(a) == [("original", [3, 7], True)]
    said.clear()
    assert T.status([str(a.dv)], log=said.append) == 0 and said[0].startswith("hi8_t_repaired.dv: ORIGINAL")
    assert T.verify(str(a.dv), None, log=said.append) == 0 and "the file is hi8_t.dv, byte for byte" in said[-1]
    put(a.dv, 7, a.rep[7])
    said.clear()
    assert T.status([str(a.dv)], log=said.append) == 0
    assert said[0] == "hi8_t_repaired.dv: MIXED -- 1 as repaired (7); 1 as captured (3); 1 unchanged by the repair (5)"
    assert T.verify(str(a.dv), None, log=said.append) == 0 and ", 1 unchanged by the repair;" in said[-1]
    assert T.switch(str(a.dv), None, "repaired", yes=True, log=lambda *x: None) == 0
    assert T.verify(str(a.dv), None, log=said.append) == 0
    assert said[-1].startswith("REPAIRED") and "byte for byte" in said[-1]
    # A record whose every frame is unchanged: nothing to switch.
    (tmp_path / "b").mkdir()
    b = make_archive(tmp_path / "b", repaired=(), unchanged=(4,))
    said.clear()
    assert T.status([str(b.dv)], log=said.append) == 0
    assert said[0] == "hi8_t_repaired.dv: UNCHANGED -- the repair left all 1 recorded frame(s) as captured"
    assert T.switch(str(b.dv), None, None, yes=True, log=said.append) == 0
    assert said[-1] == "Nothing to write: the repair changed none of its frames." and not logged(b)


def test_the_record_switched_is_the_current_one_beside_the_dv(tmp_path):
    a = make_archive(tmp_path)
    # A newer run on the same capture superseding the first: the first is left out.
    newer = tmp_path / "hi8_t.dv.dv-repair_20260202_000000"
    shutil.copytree(a.sidecar, newer)
    record = dict(a.record, repaired_at="2026-02-02T00:00:00+00:00",
                  supersedes=[str(a.sidecar / "repair_record.json")])
    (newer / "repair_record.json").write_text(json.dumps(record))
    assert T.chosen_record(str(a.dv), None) == str(newer)
    # Two current: the one to switch must be given.
    (newer / "repair_record.json").write_text(json.dumps(dict(record, supersedes=[])))
    with pytest.raises(T.Refused, match="2 repair records name .*--record"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    said = []
    assert T.switch(str(a.dv), str(newer), "original", yes=True, log=said.append) == 0
    assert logged(SimpleNamespace(sidecar=newer)) == [("original", [3, 7], True)]
    assert said[-1].endswith(shlex.join(["verify", str(a.dv), "--record", str(newer)]))


def test_an_earlier_tools_record_is_listed_and_not_switched(tmp_path):
    a = make_archive(tmp_path)
    shutil.rmtree(a.sidecar)
    old = tmp_path / "hi8_t.dv-repair_20250101_000000"
    old.mkdir()
    (old / "repair_record.json").write_text(json.dumps({
        "version": 1, "frame_bytes": FB, "original": str(a.capture), "output": str(a.dv),
        "original_start_frame": 3, "original_end_frame": 3}))
    said = []
    assert T.status([str(tmp_path)], log=said.append) == 0
    assert said == [f"hi8_t_repaired.dv: earlier repair {old.name} -- made by an earlier tool; "
                    "not switched by this program"]
    with pytest.raises(T.Refused, match="made by an earlier tool"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)
    said.clear()
    (tmp_path / "elsewhere").mkdir()
    assert T.status([str(tmp_path / "elsewhere")], log=said.append) == 0 and said[-1].endswith(": no repair records")
    assert T.status([str(tmp_path / "missing.dv")], log=said.append) == 1 and said[-1].endswith(": not found")
    assert T.status([str(a.capture)], log=said.append) == 1 and said[-1].endswith("no repair record beside it names it")


def earlier_tools_record(folder, made_on, made, when="20250101_000000"):
    sidecar = folder / f"{Path(made_on).name}-repair_{when}"
    sidecar.mkdir()
    (sidecar / "repair_record.json").write_text(json.dumps({
        "version": 1, "frame_bytes": FB, "original": str(made_on), "output": str(made),
        "original_start_frame": 5, "original_end_frame": 5}))
    return sidecar


def test_a_repair_made_again_from_the_capture_replaces_the_earlier_tools(tmp_path):
    """The 1998-99 tape: an earlier tool repaired <capture>_repaired.dv; a run
    made from the capture replaces that file and supersedes its record."""
    a = make_archive(tmp_path)
    old = earlier_tools_record(tmp_path, a.capture, a.dv)
    record = dict(a.record, supersedes=[str(old / "repair_record.json")])
    (a.sidecar / "repair_record.json").write_text(json.dumps(record))
    said = []
    assert T.status([str(tmp_path)], log=said.append) == 0
    assert said[0].startswith("hi8_t_repaired.dv: REPAIRED") and not any("earlier tool" in x for x in said)
    assert T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.capture.read_bytes()


def test_a_repair_of_a_file_already_repaired_switches_back_to_that_file(tmp_path):
    """The 2002 tape: the capture is gone, its earlier tool's repair is the
    input, and a run repairs that file in place -- switchable back to the
    input, not to the capture before the earlier repair."""
    a = make_archive(tmp_path)
    a.capture.unlink()
    earlier_tools_record(tmp_path, tmp_path / "hi8_t.dv", a.dv)
    input_file = b"".join(a.data)                    # the earlier repair, already in the input
    record = dict(a.record, source=dict(a.record["source"], path=str(a.dv)))
    (a.sidecar / "repair_record.json").write_text(json.dumps(record))
    said = []
    assert T.status([str(tmp_path)], log=said.append) == 0
    assert said[0].startswith("hi8_t_repaired.dv: REPAIRED")
    assert "its input was already a repaired file" in said[2]
    assert said[3].startswith("hi8_t_repaired.dv: earlier repair hi8_t.dv-repair_20250101_000000")
    said.clear()
    assert T.switch(str(a.dv), None, "original", yes=True, log=said.append) == 0
    assert a.dv.read_bytes() == input_file and "as this repair found them" in "\n".join(said)
    said.clear()
    assert T.verify(str(a.dv), None, log=said.append) == 0 and "the file is hi8_t_repaired.dv, byte" in said[-1]


def test_a_copy_kept_beside_the_captures_works_without_the_repository(tmp_path):
    a = make_archive(tmp_path)
    shutil.copy2(HERE / "dv_repair_toggle.py", tmp_path)

    def run(*args, answer=None):
        return subprocess.run([sys.executable, "-I", "dv_repair_toggle.py", *args], cwd=tmp_path, input=answer,
                              capture_output=True, text=True, timeout=60)
    got = run("status")
    assert got.returncode == 0 and "hi8_t_repaired.dv: REPAIRED" in got.stdout
    got = run("toggle", a.dv.name, answer="y\n")
    assert got.returncode == 0 and "is ORIGINAL" in got.stdout, got.stderr
    assert a.dv.read_bytes() == a.capture.read_bytes()
    got = run("verify", a.dv.name)
    assert got.returncode == 0 and "the file is hi8_t.dv, byte for byte" in got.stdout
    got = run("toggle", a.dv.name, answer="y\n")
    assert got.returncode == 0 and a.dv.read_bytes() == b"".join(a.rep)


def make_layers(folder, total=10):
    """A capture repaired three times in turn, each repair made on the file
    the one before made, all kept as one file of the repaired name: the
    first repairs frame 3, the second frame 5, the third frames 3 and 5
    again -- over both earlier layers. The file is the third's output. (the
    file, each state's bytes from the capture on, the sidecars oldest
    first)"""
    rng = random.Random("layers")
    states = [[rng.randbytes(FB) for _ in range(total)]]
    dv = folder / "hi8_t_repaired.dv"
    sidecars = []
    for made_on, when, frames in (("hi8_t.dv", "20260101_000000", (3,)), (dv.name, "20260201_000000", (5,)),
                                  (dv.name, "20260301_000000", (3, 5))):
        before, after = states[-1], list(states[-1])
        for f in frames:
            frame = bytearray(before[f])
            frame[1000:60000] = rng.randbytes(59000)
            after[f] = bytes(frame)
        sidecar = folder / f"{made_on}-repair_{when}"
        (sidecar / "original").mkdir(parents=True)
        (sidecar / "repaired").mkdir()
        entries = []
        for f in frames:
            (sidecar / "original" / f"f{f:07d}.dv").write_bytes(before[f])
            (sidecar / "repaired" / f"f{f:07d}.dv").write_bytes(after[f])
            entries.append({"frame": f, "original": f"original/f{f:07d}.dv", "repaired": f"repaired/f{f:07d}.dv",
                            "original_sha256": sha(before[f]), "repaired_sha256": sha(after[f])})
        with gzip.open(sidecar / "source_frames.sha256.gz", "wt", encoding="ascii") as fh:
            fh.write("".join(sha(d) + "\n" for d in before))
        (sidecar / "repair_record.json").write_text(json.dumps({
            "version": 2, "frame_bytes": FB,
            "source": {"path": str(folder / made_on), "sha256": sha(b"".join(before)), "frames": total},
            "output": {"name": dv.name, "sha256": sha(b"".join(after)), "size": total * FB},
            "source_frames_sha256": "source_frames.sha256.gz", "supersedes": [], "frames": entries}))
        states.append(after)
        sidecars.append(str(sidecar))
    dv.write_bytes(b"".join(states[-1]))
    return SimpleNamespace(dv=dv, states=[b"".join(s) for s in states], sidecars=sidecars)


# Three layers, the third repairing again frames both earlier ones repaired.
# An older layer is switched only once every frame a later one changed is as
# its own input had it -- refused before, with nothing written and the
# layers to switch first named, the newest first. Frame 5 then is the
# second's input, not the third's (the third's input is the second's
# repair): a check of each later layer against its own input would refuse
# what is right. Every switch, both ways, the newest first, then works.
def test_an_older_layer_is_switched_only_once_every_later_one_is_original(tmp_path):
    a = make_layers(tmp_path)
    first, second, third = a.sidecars
    names = [os.path.basename(s) for s in a.sidecars]
    with pytest.raises(T.Refused, match="3 repair records name"):
        T.switch(str(a.dv), None, "original", yes=True, log=lambda *x: None)

    def refused(record, *frames_and_names):
        with pytest.raises(T.Refused) as got:
            T.switch(str(a.dv), record, "original", yes=True, log=lambda *x: None)
        assert all(x in str(got.value) for x in frames_and_names) and "nothing written" in str(got.value)
        assert not (Path(record) / "backout.json").exists()
        return str(got.value)
    now = a.dv.read_bytes()
    assert refused(first, "neither as captured nor as repaired", f"newest first: {names[2]}, {names[1]}")
    assert refused(second, "neither as captured nor as repaired", f"newest first: {names[2]}")
    assert a.dv.read_bytes() == now == a.states[3]
    assert T.switch(str(a.dv), third, "original", yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.states[2]
    assert refused(first, "a later repair changed are not as this repair's input had them (5)")
    assert a.dv.read_bytes() == a.states[2]
    assert T.switch(str(a.dv), second, "original", yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.states[1]
    third_on_5 = next(fr for fr in json.loads((Path(third) / "repair_record.json").read_text())["frames"]
                      if fr["frame"] == 5)
    assert sha(a.states[1][5 * FB:6 * FB]) != third_on_5["original_sha256"]
    assert T.switch(str(a.dv), first, "original", yes=True, log=lambda *x: None) == 0
    assert a.dv.read_bytes() == a.states[0]
    for record, state in ((first, 1), (second, 2), (third, 3)):
        assert T.switch(str(a.dv), record, "repaired", yes=True, log=lambda *x: None) == 0
        assert a.dv.read_bytes() == a.states[state]
    assert T.verify(str(a.dv), third, log=lambda *x: None) == 0
