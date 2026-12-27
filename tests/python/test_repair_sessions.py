"""Tests for apply_repairs.py's repair sessions: one tape's repair from the DV
named to the archive and its mirror -- a first repair, a repaired file
repaired again with its earlier repairs kept, the input checked before
anything is repaired, a copy back stopped part way, and the newest layer
backed out -- and for the layers a file's records say made it, read from
their hashes alone."""
import contextlib
import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import types
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "capture" / "QualityChecks" / "Dropouts"
spec = importlib.util.spec_from_file_location("apply_repairs", HERE / "apply_repairs.py")
A = importlib.util.module_from_spec(spec)
spec.loader.exec_module(A)
P = A.P
spec = importlib.util.spec_from_file_location("review_repairs", HERE / "review_repairs.py")
R = importlib.util.module_from_spec(spec)
spec.loader.exec_module(R)

needs_tools = pytest.mark.skipif(not all(shutil.which(x) for x in ("ffmpeg", "rsync", "findmnt")),
                                 reason="ffmpeg makes and repairs the capture; copy_back.sh uses rsync and findmnt")

# A line on one field of frames 30, 45-46 and 50 of a moving test picture,
# each a finding decided repair.
DAMAGE = ((30, 200), (45, 101), (46, 101), (50, 220))
ROWS = [{"tape": "hi8_t", "dv_time": "00:00:01.001", "dv_frame": "30", "type": "line", "rows": "200-203",
         "field": "even", "frames": "1", "action": "repair", "verdict": "on DVD", "shown_frame": "30", "donor": ""},
        {"tape": "hi8_t", "dv_time": "00:00:01.502", "dv_frame": "45", "type": "line", "rows": "100-101",
         "field": "odd", "frames": "2", "action": "repair", "verdict": "on DVD", "shown_frame": "46", "donor": ""},
        {"tape": "hi8_t", "dv_time": "00:00:01.668", "dv_frame": "50", "type": "line", "rows": "220-223",
         "field": "even", "frames": "1", "action": "repair", "verdict": "on DVD", "shown_frame": "50", "donor": ""}]


def make_dv(path):
    damage = ",".join(f"drawbox=x=0:y={y}:w=720:h=2:color=white@1:t=fill:enable='eq(n,{n})'" for n, y in DAMAGE)
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001",
                    "-t", "2", "-vf", damage, "-an", "-target", "ntsc-dv", "-y", str(path)], check=True)


def frame(path, n):
    with open(path, "rb") as fh:
        fh.seek(n * A.FRAME_BYTES)
        return fh.read(A.FRAME_BYTES)


def digest(data_or_path):
    data = Path(data_or_path).read_bytes() if isinstance(data_or_path, (str, Path)) else data_or_path
    return hashlib.sha256(data).hexdigest()


def findings_tree(root, tape, capture):
    (root / tape).mkdir(parents=True)
    (root / tape / "events.json").write_text(json.dumps({"input": str(capture), "events": []}))
    (root / "REVIEW_PLAN.md").write_text("")


@contextlib.contextmanager
def findings_listed(rows=ROWS):
    """The findings tree's rows and decisions, as build_dropout_findings
    would read them, for the in-process build, plan and run."""
    decided = {P.bf.item_key(r): P.bf.Decision(("repair",), "") for r in rows}
    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(P.bf, "listed_rows", lambda root: rows)
        mp.setattr(P.bf, "shared_decisions", lambda root: decided)
        yield


def start(tape, dv, findings, sessions, **named):
    """A session started: (its folder, what it said)."""
    said = []
    assert A.session_start(tape, str(dv), str(findings), str(sessions), log=said.append, **named) == 0, \
        "\n".join(said)
    folder = next(line.split("Session ", 1)[1] for line in said if line.startswith("\nSession "))
    return Path(folder), said


def build(session, again=()):
    assert P.main(["build", "--session", str(session), *[x for f in again for x in ("--repair-again", str(f))]]) == 0


def judge(session, frames=None, verdict="frames"):
    """Every preview (or those of `frames`) given `verdict`."""
    previews = str(Path(session) / P.SESSION_PREVIEWS)
    for i in json.loads(Path(previews, "items.json").read_text()):
        if frames is None or i["shown"] in frames:
            P.write_review(previews, i["key"], i["tape"], verdict, "", i["fill_id"])


def copy_back(session, *args):
    return subprocess.run(["bash", str(Path(session) / A.COPY_BACK), *args], capture_output=True, text=True,
                          timeout=300)


def session_json(session):
    return json.loads((Path(session) / P.SESSION).read_text())


def record_of(folder):
    return json.loads((Path(folder) / A.RECORD).read_text())


@pytest.fixture(scope="module")
def layered(tmp_path_factory):
    """A capture repaired twice, each time in a session and copied back with
    the session's copy_back.sh: first frames 30 and 45-46 of hi8_t.dv, into
    hi8_t_repaired.dv; then, the capture deleted as in the archive, frame 50
    of hi8_t_repaired.dv, every finding previewed given a verdict -- those
    repaired before left out of the previews, and frame 30 planned again
    once previewed with --repair-again. A mirror folder holds the first
    repair as copied there."""
    pytest.importorskip("PIL")
    if not all(shutil.which(x) for x in ("ffmpeg", "rsync", "findmnt")):
        pytest.skip("ffmpeg, rsync and findmnt are needed")
    base = tmp_path_factory.mktemp("layered")
    capture, mirror, sessions = base / "capture", base / "mirror", base / "sessions"
    capture.mkdir()
    mirror.mkdir()
    dv = capture / "hi8_t.dv"
    make_dv(dv)
    findings = base / "findings"
    findings_tree(findings, "hi8_t", dv)
    captured = dv.read_bytes()
    quiet = []
    with findings_listed():
        one, said_one = start("hi8_t", dv, findings, sessions)
        build(one)
        judge(one, {30, 45, 46})
        assert A.session_plan(str(one), log=quiet.append) == 0
        assert A.session_run(str(one), log=quiet.append) == 0
    archived_one = copy_back(one, "archive")
    assert archived_one.returncode == 0, archived_one.stdout + archived_one.stderr
    repaired = capture / "hi8_t_repaired.dv"
    first = session_json(one)["record"]
    layer_one = repaired.read_bytes()
    # The mirror as copied after the first repair: the same size and
    # modification time the second leaves.
    shutil.copy2(repaired, mirror / repaired.name)
    shutil.copytree(capture / first, mirror / first)
    dv.unlink()
    with findings_listed():
        two, said_two = start("hi8_t", repaired, findings, sessions)
        build(two)
        judge(two)
        left_two = P.read_left_out(str(two / P.SESSION_PREVIEWS))
        planned, unbuilt, again = [], [], []
        assert A.session_plan(str(two), details=True, log=planned.append) == 0, "\n".join(planned)
        assert A.session_plan(str(two), True, [30], log=unbuilt.append) == 0, "\n".join(unbuilt)
        build(two, [30])
        judge(two, {30})
        assert A.session_plan(str(two), True, [30], log=again.append) == 0, "\n".join(again)
        build(two)
        assert A.session_run(str(two), log=quiet.append) == 0
    archived_two = copy_back(two, "archive")
    assert archived_two.returncode == 0, archived_two.stdout + archived_two.stderr
    return {"base": base, "capture": capture, "mirror": mirror, "findings": findings, "captured": captured,
            "layer_one": layer_one, "repaired": repaired, "one": one, "two": two, "first": first,
            "second": session_json(two)["record"], "said_one": said_one, "said_two": said_two,
            "planned": planned, "unbuilt": unbuilt, "again": again, "left_two": left_two,
            "archived_one": archived_one.stdout,
            "archived_two": archived_two.stdout}


# A first repair: no record knows the file, so the SHA-256 read at the start
# is its input's; the copy back is checked by that and the session returned.
@needs_tools
def test_a_first_repair_starts_from_the_hash_it_reads(layered):
    s = session_json(layered["one"])
    assert s["start"] == "new" and s["layers"] == [] and s["input"]["sha256"] == digest(layered["captured"])
    assert any("a first repair" in line for line in layered["said_one"])
    record = record_of(layered["capture"] / layered["first"])
    assert [f["frame"] for f in record["frames"]] == [30, 45, 46] and record["follows"] is None
    assert record["source"]["sha256"] == s["input"]["sha256"] and record["output"]["sha256"] == digest(layered["layer_one"])
    assert s["returned_at"] and s["output_sha256"] == record["output"]["sha256"]
    assert "RETURNED" in layered["archived_one"] and "--ignore-times" in (layered["one"] / A.COPY_BACK).read_text()
    work = layered["one"] / A.SESSION_WORK / "hi8_t"
    assert not list(work.glob("*.dv")) and not (work / layered["first"]).exists()
    said = []
    assert A.session_status(str(layered["one"]), "", "returned", log=said.append) == 0
    assert A.session_run(str(layered["one"]), log=said.append) == 0 and "Nothing to do" in said[-1]


# The second repair, on the repaired file: its history read from the first
# record's output SHA-256, the frames that record repaired reported and kept
# -- left out of the previews, and named so -- and exactly one frame
# repaired; every other byte is the first repair's.
@needs_tools
def test_a_repaired_file_is_repaired_again_keeping_its_earlier_repairs(layered):
    s = session_json(layered["two"])
    first, second = layered["first"], layered["second"]
    assert s["start"] == "recorded" and [x["name"] for x in s["layers"]] == [first]
    assert s["input"]["sha256"] == digest(layered["layer_one"])
    assert any("Repaired before" in line and "00:00:01.001 (f30)" in line for line in layered["said_two"])
    planned = "\n".join(layered["planned"])
    assert "Repaired before, left as they are unless named with --repair-again: 3 frame(s)" in planned
    assert {(e["frame"], e["why"].split(":")[0]) for e in layered["left_two"]} == \
        {("30", P.REPAIRED_BEFORE), ("45", P.REPAIRED_BEFORE)}
    assert "kept f30" not in planned and "Decided repair, but not previewed" not in planned
    assert "f50" in planned and "Checks: 0 refusal(s)" in planned
    record = record_of(layered["capture"] / second)
    assert [f["frame"] for f in record["frames"]] == [50] and record["follows"] == first
    assert record["kept"] == [] and record["repaired_again"] == []
    assert record["source"]["sha256"] == digest(layered["layer_one"])
    now = layered["repaired"]
    assert digest(now) == record["output"]["sha256"] == s["output_sha256"]
    for n in range(len(layered["layer_one"]) // A.FRAME_BYTES):
        was = layered["layer_one"][n * A.FRAME_BYTES:(n + 1) * A.FRAME_BYTES]
        assert (frame(now, n) != was) == (n == 50), n
    for n in (30, 45, 46):           # the first repair's frames, as it made them
        assert frame(now, n) != layered["captured"][n * A.FRAME_BYTES:(n + 1) * A.FRAME_BYTES]
    # The strict check takes only the newest layer's exact output; verify
    # against the older record calls the newer repair's frame different.
    said = []
    assert A.archive_check(str(now), str(layered["capture"] / second), log=said.append) == 0
    assert "ARCHIVE CHECK OK" in said[-1] and any(first in line for line in said)
    assert A.archive_check(str(now), str(layered["capture"] / first), log=said.append) == 1
    assert A.verify_command(str(now), str(layered["capture"] / second), log=said.append) == 0
    assert any("byte for byte the file this record made" in line for line in said)
    assert A.verify_command(str(now), str(layered["capture"] / first), log=said.append) == 1
    readme = (layered["capture"] / second / "README.md").read_text()
    assert f"output of the earlier repair in `{first}`" in readme and "archive-check" in readme


# A frame repaired before is repaired again only when named -- previewed
# so, and planned so: then on top of the earlier repair. Named in the plan
# with no preview of it accepted, it is said not to be. Naming one no repair
# made is refused.
@needs_tools
def test_repair_again_names_a_frame_repaired_before(layered):
    unbuilt = "\n".join(layered["unbuilt"])
    assert "Named with --repair-again, but no preview of it accepted, so not repaired again: 00:00:01.001 (f30)" \
        in unbuilt and "again f30" not in unbuilt
    again = "\n".join(layered["again"])
    assert "again f30: repaired on top of" in again and "Repaired again, on top of an earlier repair" in again
    assert "Named with --repair-again" not in again
    assert "session run --session" in again and "--repair-again 30" in again
    said = []
    assert A.session_plan(str(layered["two"]), False, [50], log=said.append) == 1
    assert "returned" in said[-1]                         # a returned session plans nothing
    s = session_json(layered["two"])
    s["folder"] = str(layered["two"])
    assert "not repaired before" in A.again_problem(s, [50]) and not A.again_problem(s, [30, 45])


# The mirror drive's copy of the first repair has the same size and
# modification time as the second: a plain rsync would skip it.
# copy_back.sh copies it whatever they are, and checks it there.
@needs_tools
def test_the_mirror_copy_is_taken_whatever_its_size_and_time(layered):
    mirror, name = layered["mirror"], layered["repaired"].name
    st, there = os.stat(layered["repaired"]), os.stat(mirror / name)
    assert (st.st_size, st.st_mtime_ns) == (there.st_size, there.st_mtime_ns)
    plain = subprocess.run(["rsync", "-a", "--dry-run", "--itemize-changes", str(layered["repaired"]), f"{mirror}/"],
                           capture_output=True, text=True, check=True)
    assert name not in plain.stdout                      # skipped: the trap the script avoids
    got = copy_back(layered["two"], "mirror", str(mirror))
    assert got.returncode == 0, got.stdout + got.stderr
    assert "MIRROR OK" in got.stdout and digest(mirror / name) == digest(layered["repaired"])
    assert A.archive_check(str(mirror / name), str(mirror / layered["second"]), log=lambda *a: None) == 0
    refused = copy_back(layered["two"], "mirror", str(layered["capture"]))
    assert refused.returncode == 1 and "capture's own folder" in refused.stderr
    assert copy_back(layered["two"], "mirror").returncode == 2


# Three layers, the third repairing again (--repair-again) the frame the
# second repaired, so the second's bytes are nowhere in the file. Undoing
# the first or second out of order is refused with nothing written -- the
# whole file read first -- naming the layers to back out, the newest first.
# Backed out newest first, each step leaves the layer before's exact
# output; that output is the same bytes as a stale copy of it, so a check
# or a session takes it only with its state named. A kept frame not whole
# in its record refuses a backout before any frame is written.
@needs_tools
def test_layers_are_backed_out_newest_first_and_only_whole(layered, tmp_path):
    capture = tmp_path / "capture"
    shutil.copytree(layered["capture"], capture)
    dv, first, second = capture / layered["repaired"].name, capture / layered["first"], capture / layered["second"]
    quiet, said = [], []
    with findings_listed():
        three, _ = start("hi8_t", dv, layered["findings"], tmp_path / "sessions")
        build(three, [50])
        judge(three, {50})
        assert A.session_run(str(three), [50], log=quiet.append) == 0, "\n".join(quiet)
    got = copy_back(three, "archive")
    assert got.returncode == 0, got.stdout + got.stderr
    third = capture / session_json(three)["record"]
    redone, before = record_of(third), record_of(second)
    assert [f["frame"] for f in redone["frames"]] == [50] and redone["repaired_again"] == [[50, str(second / A.RECORD)]]
    assert redone["follows"] == second.name
    assert redone["frames"][0]["original_sha256"] == before["frames"][0]["repaired_sha256"] \
        != redone["frames"][0]["repaired_sha256"]                    # the second's frame 50 is gone from the file
    now = digest(dv)
    for older, later in ((first, [third.name, second.name]), (second, [third.name])):
        said.clear()
        assert A.backout(str(dv), str(older), log=said.append) == 1
        assert said[-1].endswith(f"the newest first: {', '.join(later)}: nothing written") and digest(dv) == now
        assert not (older / "backout.json").exists()
    # The newest backed out: exactly the second's output -- the same bytes as
    # a copy of it left stale, which the records cannot tell apart. The file
    # keeps its modification time, as each repair kept its capture's.
    mtime = dv.stat().st_mtime_ns
    assert A.backout(str(dv), str(third), log=said.append) == 0
    assert dv.stat().st_mtime_ns == mtime
    assert digest(dv) == before["output"]["sha256"] == digest(layered["repaired"])
    said.clear()
    assert A.archive_check(str(dv), log=said.append) == 1
    assert any("later repairs of it are beside it" in line and f"--record {second}" in line for line in said)
    assert A.archive_check(str(dv), str(second), log=said.append) == 0 and "the state named" in said[-1]
    assert A.archive_check(str(dv), str(third), log=said.append) == 1
    assert A.archive_check(str(dv), unrepaired=True, log=said.append) == 1
    said.clear()
    assert A.session_start("hi8_t", str(dv), str(layered["findings"]), str(tmp_path / "other"), log=said.append) == 1
    assert "--record" in said[-1]
    s, _ = start("hi8_t", dv, layered["findings"], tmp_path / "other", record=str(second))
    got = session_json(s)
    assert [x["name"] for x in got["layers"]] == [second.name, first.name] and got["state_named"] == second.name
    assert got["later"] == [third.name] and got["made_from_this"] == [third.name]
    got["folder"] = str(s)
    assert A.session_earlier(got)["supersedes"] == [str(third / A.RECORD)]
    # The rest, newest first.
    assert A.backout(str(dv), str(second), log=said.append) == 0
    assert digest(dv) == digest(layered["layer_one"])
    assert A.archive_check(str(dv), str(first), log=said.append) == 0
    kept = first / record_of(first)["frames"][-1]["original"]
    whole = kept.read_bytes()
    kept.write_bytes(whole[:-1] + bytes([whole[-1] ^ 1]))
    said.clear()
    assert A.backout(str(dv), str(first), log=said.append) == 1
    assert "not kept whole" in said[-1] and digest(dv) == digest(layered["layer_one"])
    kept.write_bytes(whole)
    assert A.backout(str(dv), str(first), log=said.append) == 0
    assert digest(dv) == digest(layered["captured"])
    # Every layer backed out: the capture, byte for byte -- taken as such
    # only when named so.
    said.clear()
    assert A.archive_check(str(dv), log=said.append) == 1
    assert A.archive_check(str(dv), unrepaired=True, log=said.append) == 0 and "no repair record made" in said[-1]


def namespaces_work() -> bool:
    try:
        return subprocess.run(["unshare", "--user", "--map-root-user", "--mount", "true"], capture_output=True,
                              timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def in_namespace(tmp_path, body, *args, fail_ro=False):
    """`body` run by bash in a user and mount namespace -- `drive` (its $1)
    holding two tmpfs mounts stacked, the upper read-only, and a folder in
    it -- with copy_back.sh written for a session whose capture's folder is
    that folder (its $2), its tool a stand-in that says what it was asked.
    `mount` is a stand-in too: it remounts the mount (bind) rather than its
    filesystem, which a namespace may not, and with `fail_ro` refuses to
    make it read-only."""
    session, drive, shims, work = tmp_path / "session", tmp_path / "drive", tmp_path / "bin", tmp_path / "work"
    for d in (session, drive, shims, work / "hi8_t.dv-repair_x"):
        d.mkdir(parents=True)
    (work / "hi8_t_repaired.dv").write_bytes(b"repaired")
    (work / "hi8_t.dv-repair_x" / A.RECORD).write_text("{}")
    t = types.SimpleNamespace(state={"out": "hi8_t_repaired.dv", "artifacts": "hi8_t.dv-repair_x",
                                     "output_sha256": "0" * 64},
                              copy=str(work / "hi8_t_repaired.dv"), artifacts=str(work / "hi8_t.dv-repair_x"))
    script = session / A.COPY_BACK
    A.write_copy_back(str(script), t, {"folder": str(session), "dv": str(drive / "folder" / "hi8_t.dv"),
                                       "tape": "hi8_t"})
    tool = tmp_path / "tool.py"
    tool.write_text("import sys\nprint('TOOL', *sys.argv[1:])\n")
    script.write_text("\n".join(f"TOOL={tool}" if line.startswith("TOOL=") else line
                                for line in script.read_text().splitlines()) + "\n")
    (shims / "sudo").write_text('#!/bin/bash\nexec "$@"\n')
    (shims / "mount").write_text('#!/bin/bash\necho "mount $*" >> "$MOUNT_LOG"\n'
                                 'if [[ $1 == -o && $2 == remount,* ]]; then\n'
                                 '    if [[ $2 == remount,ro && -n $FAIL_RO ]]; then echo "mount: busy" >&2; exit 32; fi\n'
                                 '    exec /usr/bin/mount -o "remount,bind,${2#remount,}" "$3"\nfi\n'
                                 'exec /usr/bin/mount "$@"\n')
    for shim in shims.iterdir():
        shim.chmod(0o755)
    setup = r"""
set -u
drive=$1
state() { python3 -c 'import os, sys; print("ro" if os.statvfs(sys.argv[1]).f_flag & os.ST_RDONLY else "rw")' "$1"; }
/usr/bin/mount -t tmpfs lower "$drive"
/usr/bin/mount -t tmpfs upper "$drive"
mkdir "$drive/folder"
echo "rows $(findmnt -no TARGET --target "$drive/folder" | wc -l)"
/usr/bin/mount -o remount,bind,ro "$drive"
"""
    return subprocess.run(["unshare", "--user", "--map-root-user", "--mount", "bash", "-c", setup + body, "test",
                           str(drive), str(script), *args], capture_output=True, text=True, timeout=60,
                          env=dict(os.environ, PATH=f"{shims}:{os.environ['PATH']}", MOUNT_LOG=str(tmp_path / "log"),
                                   FAIL_RO="1" if fail_ro else ""))


namespaces = pytest.mark.skipif(not shutil.which("unshare") or not namespaces_work(),
                                reason="needs unprivileged mount namespaces, which Ubuntu blocks in an ordinary "
                                       "terminal: run from VS Code's integrated terminal (see tests/README.md)")


# copy_back.sh remounts the one mount its folder is on -- the one a write
# there meets, with two mounts stacked on one mount point, as findmnt then
# lists two rows -- read-write for the copy alone, and read-only again when
# the copy ends, fails or is stopped, or as soon as it is released; a folder
# on a writable mount is left as it is. The archive step runs session return
# only after the drive is read-only again.
@namespaces
def test_copy_back_remounts_the_one_mount_its_folder_is_on(tmp_path):
    body = r"""
source "$2"
echo "start $(state "$drive/folder")"
(set -e; writable "$drive/folder"; echo "during $(state "$drive/folder")"; touch "$drive/folder/copied")
echo "ended $(state "$drive/folder") $(ls "$drive/folder")"
(set -e; writable "$drive/folder"; false; echo never)
echo "failed $(state "$drive/folder")"
(set -e; writable "$drive/folder"; kill -INT $BASHPID; sleep 5; echo never)
echo "stopped $(state "$drive/folder")"
(set -e; writable "$drive/folder"; release; echo "released $(state "$drive/folder")"
 touch "$drive/folder/late" 2>/dev/null || echo "write refused")
bash "$2" archive
echo "archive exit $? $(state "$drive/folder")"
/usr/bin/mount -o remount,bind,rw "$drive"
: > "$MOUNT_LOG"
(set -e; writable "$drive/folder"; echo "writable left $(state "$drive/folder")")
echo "remounts $(wc -l < "$MOUNT_LOG")"
"""
    got = in_namespace(tmp_path, body)
    lines = got.stdout.splitlines()
    assert got.returncode == 0, got.stdout + got.stderr
    assert lines[:3] == ["rows 2", "start ro", "during rw"], got.stdout + got.stderr
    for when in ("ended ro copied", "failed ro", "stopped ro", "released ro", "write refused", "archive exit 0 ro",
                 "writable left rw", "remounts 0"):
        assert when in lines, (when, got.stdout + got.stderr)
    drive = tmp_path / "drive"
    assert lines.count(f"{drive}: mounted ro") == 5 and "never" not in lines and "[ERROR]" not in got.stderr
    asked = [line for line in lines if line.startswith("TOOL ")]
    assert [a.split()[1:3] for a in asked] == [["session", "status"], ["session", "return"]]
    assert lines.index(f"{drive}: mounted ro", lines.index("released ro") + 1) < lines.index(asked[1])


# A drive that will not go back to read-only fails the step -- whether the
# copy released it or its end did -- with the drive named, and nothing after
# the copy is done: no session return, no success said.
@namespaces
def test_a_drive_left_writable_fails_the_copy_back(tmp_path):
    body = r"""
source "$2"
(set -e; writable "$drive/folder"; release; echo never)
echo "released exit $? $(state "$drive/folder")"
/usr/bin/mount -o remount,bind,ro "$drive"
(set -e; writable "$drive/folder"; false)
echo "failed exit $? $(state "$drive/folder")"
/usr/bin/mount -o remount,bind,ro "$drive"
(set -e; writable "$drive/folder"; echo copied)
echo "ended exit $? $(state "$drive/folder")"
/usr/bin/mount -o remount,bind,ro "$drive"
bash "$2" archive
echo "archive exit $? $(state "$drive/folder")"
"""
    got = in_namespace(tmp_path, body, fail_ro=True)
    lines = got.stdout.splitlines()
    assert got.returncode == 0, got.stdout + got.stderr
    for when in ("released exit 1 rw", "failed exit 1 rw", "copied", "ended exit 1 rw", "archive exit 1 rw"):
        assert when in lines, (when, got.stdout + got.stderr)
    assert "never" not in lines and "mounted ro" not in got.stdout
    assert [line.split()[1:3] for line in lines if line.startswith("TOOL ")] == [["session", "status"]]
    assert got.stderr.count("is not read-only again (it is rw)") >= 4 and "nothing after the copy was done" in got.stderr


# A frame marked while exploring, said to be damaged in its odd lines, is
# repaired from the other field on the rows marked alone: planned so, judged
# against its still, made so and recorded so.
@needs_tools
def test_a_frame_marked_while_exploring_is_repaired_from_the_other_field(tmp_path):
    pytest.importorskip("PIL")
    capture = tmp_path / "capture"
    capture.mkdir()
    dv = capture / "hi8_t.dv"
    make_dv(dv)
    findings_tree(tmp_path / "findings", "hi8_t", dv)
    quiet = []
    with findings_listed():
        session, _ = start("hi8_t", dv, tmp_path / "findings", tmp_path / "sessions")
        build(session)
        previews, key = str(session / P.SESSION_PREVIEWS), P.manual_key("hi8_t", 5)
        P.write_hand_rows(previews, key, "hi8_t", 5, [100, 120])
        P.write_hand_field(previews, key, 5, "odd")
        build(session)
        judge(session, {5}, verdict="field")
        planned = []
        assert A.session_plan(str(session), details=True, log=planned.append) == 0, "\n".join(planned)
        assert any(line.startswith("   f5  00:00:00.167  from the other field  rows 101-119 (odd lines)")
                   for line in planned), "\n".join(planned)
        assert A.session_run(str(session), log=quiet.append) == 0, "\n".join(quiet)
    t = A.Tape(str(session / A.SESSION_WORK), "hi8_t")
    record = record_of(t.artifacts)
    assert [f["frame"] for f in record["frames"]] == [5]
    made = record["frames"][0]
    assert made["how"] == "from the other field" and made["rows"] == [[y, y] for y in range(101, 120, 2)]
    assert made["findings"][0]["finding"] == key and frame(t.copy, 5) != frame(dv, 5)


@pytest.fixture
def verified(tmp_path):
    """A first repair in a session, frame 30, verified in its work folder
    and not yet copied back."""
    pytest.importorskip("PIL")
    if not all(shutil.which(x) for x in ("ffmpeg", "rsync", "findmnt")):
        pytest.skip("ffmpeg, rsync and findmnt are needed")
    capture = tmp_path / "capture"
    capture.mkdir()
    dv = capture / "hi8_t.dv"
    make_dv(dv)
    findings_tree(tmp_path / "findings", "hi8_t", dv)
    with findings_listed():
        session, _ = start("hi8_t", dv, tmp_path / "findings", tmp_path / "sessions")
        build(session)
        judge(session, {30})
    return {"dv": dv, "capture": capture, "session": session, "findings": tmp_path / "findings",
            "work": session / A.SESSION_WORK}


# The DV changed between planning and running is refused before anything
# is copied; one that reads otherwise than the session's SHA-256 when it is
# copied -- whatever its identity says -- is refused before anything is
# repaired, the copy dropped.
@needs_tools
def test_an_input_changed_since_the_session_began_is_never_repaired(verified):
    session, dv = verified["session"], verified["dv"]
    said = []
    with findings_listed():
        assert A.session_plan(str(session), log=said.append) == 0
    data = bytearray(dv.read_bytes())
    data[10 * A.FRAME_BYTES + 6000] ^= 0xFF
    st = os.stat(dv)
    dv.write_bytes(bytes(data))
    os.utime(dv, ns=(st.st_atime_ns, st.st_mtime_ns))    # the same size and time; its change time is not
    with findings_listed():
        assert A.session_plan(str(session), log=said.append) == 1 and "has changed since" in said[-1]
        assert A.session_run(str(session), log=said.append) == 1 and "ctime_ns" in said[-1]
    assert P.main(["build", "--session", str(session)]) == 1
    assert not verified["work"].exists()
    # Content other than the SHA-256 read at the start, its identity (and so
    # the previews' and verdicts') as the session has it: only the hash of
    # the copy tells, and it does before anything is repaired.
    s = session_json(session)
    s["input"]["sha256"] = "0" * 64
    s["input"].update(P.input_identity(str(dv)))
    (session / P.SESSION).write_text(json.dumps(s))
    with findings_listed():
        build(session)
        judge(session, {30})
        assert A.session_plan(str(session), log=said.append) == 0
        with pytest.raises(A.Refused, match="not the file the session began with"):
            A.session_run(str(session), log=said.append)
    tape = verified["work"] / "hi8_t"
    assert not list(tape.glob("*.dv*")) and not list(tape.glob("*-repair_*"))
    assert not list(verified["capture"].glob("*-repair_*"))


# A copy back stopped part way -- the DV part copied, the record folder not
# whole, a partial file left -- is not taken, and the work copy is kept; the
# script run again finishes it.
@needs_tools
def test_a_copy_back_stopped_part_way_is_taken_up(verified):
    session, capture = verified["session"], verified["capture"]
    said = []
    with findings_listed():
        assert A.session_run(str(session), log=said.append) == 0
    assert any("copy_back.sh" in line and "archive" in line for line in said)
    t = A.Tape(str(verified["work"]), "hi8_t")
    assert t.stage == "verified"
    # What the review says to do next is the session's script, never a
    # plain copy and `run`.
    after_review = "\n".join(R.next_steps(t.artifacts))
    assert f"bash {session / A.COPY_BACK} archive" in after_review and "mirror" in after_review
    assert "cp --preserve" not in after_review and "apply_repairs.py run" not in after_review
    assert A.session_return(str(session), log=said.append) == 1 and "not copied back" in said[-1]
    target = capture / t.state["out"]
    target.write_bytes(Path(t.copy).read_bytes()[:30 * A.FRAME_BYTES])
    shutil.copytree(t.artifacts, capture / t.state["artifacts"])
    (capture / t.state["artifacts"] / "README.md").unlink()
    (capture / f".{t.state['out']}.Ab12Cd").write_bytes(b"partial")
    said.clear()
    assert A.session_return(str(session), log=said.append) == 1
    assert any("[WARN]" in line and ".Ab12Cd" in line for line in said)
    assert any("not this repair's record folder, whole" in line for line in said)
    shutil.copy2(Path(t.artifacts) / "README.md", capture / t.state["artifacts"])
    said.clear()
    assert A.session_return(str(session), log=said.append) == 1         # the DV still part copied
    assert any("not as any of them made it" in line for line in said) and os.path.isfile(t.copy)
    assert session_json(session).get("returned_at") is None
    got = copy_back(session, "archive")
    assert got.returncode == 0, got.stdout + got.stderr
    assert "RETURNED" in got.stdout and not os.path.exists(t.copy)
    assert digest(target) == session_json(session)["output_sha256"]


# ---------------------------------------------------------------- layers from records alone

def dv_file(path, *contents):
    path.write_bytes(b"".join(c * A.FRAME_BYTES for c in contents))
    return path


def write_record(folder, record):
    folder.mkdir()
    (folder / A.RECORD).write_text(json.dumps(record))
    return str(folder / A.RECORD)


def v2(source_path, source_sha, output_name, output_sha, frames, total=3, supersedes=()):
    return {"version": 2, "source": {"path": source_path, "sha256": source_sha, "frames": total},
            "output": {"name": output_name, "sha256": output_sha},
            "frames": [{"frame": f, "repaired_sha256": "r" * 64, "original_sha256": "o" * 64} for f in frames],
            "supersedes": list(supersedes)}


def v1(original, output, output_sha, first, total=3):
    return {"version": 1, "original": original, "output": output, "output_sha256": output_sha,
            "original_start_frame": first, "original_end_frame": first, "original_total_frames": total}


# The 1998 case: a repair of dv_replace_frames.sh's superseded by a later one
# made from the same capture. The file is the later one's output: its
# history is that one alone, and the earlier record is history -- whatever
# its folder's time says -- holding no frame.
def test_superseded_records_are_history_not_layers(tmp_path):
    dv = dv_file(tmp_path / "hi8_s_repaired.dv", b"a", b"b", b"c")
    sept = write_record(tmp_path / "hi8_s.dv-repair_20991231_235959",       # a later folder time, on purpose
                        v1("/old/hi8_s.dv", "/old/hi8_s_repaired.dv", "6b" * 32, 1))
    write_record(tmp_path / "hi8_s.dv-repair_20261028_115142",
                 v2("/old/hi8_s.dv", "3d" * 32, dv.name, digest(dv), [0, 1], supersedes=[sept]))
    got = A.layers_of(str(dv), digest(dv))
    assert [x["name"] for x in got["chain"]] == ["hi8_s.dv-repair_20261028_115142"] and got["start"] == "recorded"
    assert [(y["name"], why) for y, why in got["inactive"]] == [
        ("hi8_s.dv-repair_20991231_235959", "superseded by hi8_s.dv-repair_20261028_115142")]
    held = A.chain_protected(str(tmp_path), got["chain"])
    assert held == {f: str(tmp_path / "hi8_s.dv-repair_20261028_115142" / A.RECORD) for f in (0, 1)}
    lines = "\n".join(A.history_lines(str(dv), digest(dv), got))
    assert "superseded by" in lines and "SHA-256 " + "3d" * 32 in lines


# The 2002 case: a repair of dv_replace_frames.sh's, then a repair of its
# output. The history starts at the legacy record, which keeps no SHA-256
# of what it was made from -- said, never taken for verified. Backed out,
# the later repair is history, and the legacy record the file's only layer.
def test_a_legacy_record_starts_the_history_without_an_input_hash(tmp_path):
    dv = dv_file(tmp_path / "hi8_s_repaired.dv", b"a", b"b", b"c")
    july_output = digest(b"a" * A.FRAME_BYTES + b"x" * A.FRAME_BYTES + b"c" * A.FRAME_BYTES)
    write_record(tmp_path / "hi8_s.dv-repair_20260726_172809",
                 v1("/old/hi8_s.dv", "/old/hi8_s_repaired.dv", july_output, 2))
    write_record(tmp_path / "hi8_s_repaired.dv-repair_20261029_163836",
                 v2("/old/hi8_s_repaired.dv", july_output, dv.name, digest(dv), [1]))
    got = A.layers_of(str(dv), digest(dv))
    july, october = "hi8_s.dv-repair_20260726_172809", "hi8_s_repaired.dv-repair_20261029_163836"
    assert [x["name"] for x in got["chain"]] == [october, july] and got["start"] == "legacy"
    assert A.chain_protected(str(tmp_path), got["chain"]) == {
        1: str(tmp_path / october / A.RECORD), 2: str(tmp_path / july / A.RECORD)}
    lines = "\n".join(A.history_lines(str(dv), digest(dv), got))
    assert "Legacy start" in lines and "never recorded" in lines and "verified" not in lines.lower()
    # A session on it says so, and keeps it.
    findings = tmp_path / "findings"
    findings_tree(findings, "hi8_s_repaired", dv)
    s, said = start("hi8_s_repaired", dv, findings, tmp_path / "sessions")
    assert session_json(s)["start"] == "legacy" and any("Legacy start" in line for line in said)
    # The later repair backed out: the file is the legacy record's output.
    dv_file(dv, b"a", b"x", b"c")
    got = A.layers_of(str(dv), digest(dv))
    assert [x["name"] for x in got["chain"]] == [july] and got["start"] == "legacy"
    assert [(y["name"], why) for y, why in got["inactive"]] == [
        (october, "a later repair of this file, made from it as it is now: backed out, or this copy is stale")]
    assert got["later"] == got["made_from_this"] == [october]


# A history that cannot be told is refused, never guessed: a file its
# records name but did not make as it is, a file two records say they made,
# a record of a file of another length, and a repaired file whose record
# folder is missing.
def test_a_history_that_cannot_be_told_is_refused(tmp_path):
    dv = dv_file(tmp_path / "hi8_s_repaired.dv", b"a", b"b", b"c")
    write_record(tmp_path / "hi8_s.dv-repair_1", v2("/old/hi8_s.dv", "3d" * 32, dv.name, "ee" * 32, [0]))
    with pytest.raises(A.Refused, match="not as any of them made it"):
        A.layers_of(str(dv), digest(dv))
    write_record(tmp_path / "hi8_s.dv-repair_2", v2("/old/hi8_s.dv", "3d" * 32, dv.name, digest(dv), [0]))
    write_record(tmp_path / "hi8_s.dv-repair_3", v2("/old/hi8_s.dv", "3e" * 32, dv.name, digest(dv), [1]))
    with pytest.raises(A.Refused, match="2 records each say they made this very file"):
        A.layers_of(str(dv), digest(dv))
    shutil.rmtree(tmp_path / "hi8_s.dv-repair_3")
    shutil.rmtree(tmp_path / "hi8_s.dv-repair_2")
    write_record(tmp_path / "hi8_s.dv-repair_4", v2("/old/hi8_s.dv", "3d" * 32, dv.name, digest(dv), [0], total=9))
    with pytest.raises(A.Refused, match="repaired a file of 9"):
        A.layers_of(str(dv), digest(dv))
    # The record folders gone: a repaired file with no history is incomplete,
    # and so is one whose oldest record was made on a repaired file.
    for folder in tmp_path.glob("*-repair_*"):
        shutil.rmtree(folder)
    assert A.layers_of(str(dv), digest(dv))["start"] == "incomplete"
    findings = tmp_path / "findings"
    findings_tree(findings, "hi8_s", tmp_path / "hi8_s.dv")
    said = []
    assert A.session_start("hi8_s", str(dv), str(findings), str(tmp_path / "sessions"), log=said.append) == 1
    assert "record folder of a repair that made it is missing" in said[-1]
    assert A.archive_check(str(dv), log=said.append) == 1 and "FAILED" in said[-1]
    write_record(tmp_path / "hi8_s_repaired.dv-repair_5", v2("/old/hi8_s_repaired.dv", "3d" * 32, dv.name,
                                                             digest(dv), [0]))
    assert A.layers_of(str(dv), digest(dv))["start"] == "incomplete"


# A session is refused where its findings are not of the DV's history, for a
# DV named for another tape, and over an existing repaired file.
def test_a_session_is_refused_for_findings_or_names_not_of_this_dv(tmp_path):
    dv = dv_file(tmp_path / "hi8_s.dv", b"a", b"b", b"c")
    findings = tmp_path / "findings"
    findings_tree(findings, "hi8_s", tmp_path / "hi8_other.dv")
    said = []
    sessions = str(tmp_path / "sessions")
    assert A.session_start("hi8_s", str(dv), str(findings), sessions, log=said.append) == 1
    assert "neither this DV nor an input in its history" in said[-1]
    assert A.session_start("hi8_q", str(dv), str(findings), sessions, log=said.append) == 1
    assert "no tape hi8_q" in said[-1]
    findings_tree(findings, "hi8_r", dv)
    assert A.session_start("hi8_r", str(dv), str(findings), sessions, log=said.append) == 1
    assert "is not the DV of hi8_r" in said[-1]
    shutil.rmtree(findings)
    findings_tree(findings, "hi8_s", dv)
    dv_file(tmp_path / "hi8_s_repaired.dv", b"z", b"b", b"c")
    assert A.session_start("hi8_s", str(dv), str(findings), sessions, log=said.append) == 1
    assert "already exists" in said[-1]
    (tmp_path / "hi8_s_repaired.dv").unlink()
    first, _ = start("hi8_s", dv, findings, sessions)
    assert A.session_start("hi8_s", str(dv), str(findings), sessions, log=said.append) == 1
    assert "not yet returned" in said[-1] and str(first) in said[-1]
