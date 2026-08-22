"""Recovery survives failed publication and a logging pipe killed by Ctrl-C."""
import json
import hashlib
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
BATCH = ROOT / "video_processing/batch_enhance_video.sh"


def shell(command, *args):
    return subprocess.run(["bash", "-c", 'source "$1/lib/run_lib.sh"\n' + command,
                           "test", str(ROOT), *map(str, args)], capture_output=True, text=True, timeout=15)


@pytest.mark.parametrize("suffix", [".unverified", ".unverified.20261104_120000"])
def test_transcript_fallback_accepts_retained_suffixes(tmp_path, suffix):
    retained = tmp_path / ("tape.mp4" + suffix)
    retained.write_bytes(b"retained encode")
    log = tmp_path / "transcript"
    log.write_text(f"[PRESERVED] Validation did not complete; output renamed to: {retained}\n")
    body = BATCH.read_text().split("kept_output() {", 1)[1].split("\n}\n", 1)[0]
    result = shell("kept_output() {" + body + '\n}\nTRANSCRIPT=$2\nkept_output', log)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == str(retained)


def test_recovery_record_tracks_a_rename_without_losing_literal_paths(tmp_path):
    original = tmp_path / "file ' $ with\nnewline.mp4.unverified.20261104_120000"
    original.write_bytes(b"complete encode")
    final = tmp_path / "file.mp4"
    state = tmp_path / "recovery.json"
    result = shell('run_save_encode_state "$2" verified "$3" "$4" "$4"', state, original, final)
    assert result.returncode == 0, result.stderr
    original.rename(final)
    result = shell('run_read_encode_state "$2"', state)
    assert result.returncode == 0, result.stderr
    assert result.stdout.split("\0") == ["verified", str(final), str(final), str(original), ""]
    before = state.read_bytes()
    result = shell('run_save_encode_state "$2" invalid "$3" "$4"', state, original, final)
    assert result.returncode != 0
    assert state.read_bytes() == before
    final.write_bytes(b"changed after verification")
    result = shell('run_read_encode_state "$2"', state)
    assert result.returncode == 0
    assert result.stdout.split("\0")[0] == "unverified"


def test_failed_publication_manifest_update_is_resumed(tmp_path):
    run = tmp_path / "run"
    (run / "videos").mkdir(parents=True)
    kept = run / "videos/tape.mp4.unverified"
    kept.write_bytes(b"verified encode")
    final = run / "videos/tape.mp4"
    state = run / "state/recovery.json"
    body = BATCH.read_text().split("restore_verified_output() {", 1)[1].split("\n}\n", 1)[0]
    helper = "restore_verified_output() {" + body + "\n}\n"
    result = shell('run_manifest_init "$2" enhance "$3" "$2"\nrun_manifest_append "$2" videos \'{"path":"videos/tape.mp4.unverified"}\'', run, BATCH)
    assert result.returncode == 0, result.stderr
    setup = helper + '''
RUN_DIR=$2 KEPT_FILE=$3 RECOVERY_FINAL=$4 RECOVERY_RECORDED=$3 RECOVERY_STATE=$5 ENCODED_STATE=$2/state/encoded
'''
    result = shell(setup + 'run_manifest_set() { return 1; }\nrestore_verified_output', run, kept, final, state)
    assert result.returncode != 0
    assert final.read_bytes() == b"verified encode" and not kept.exists()
    assert json.loads(state.read_text())["phase"] == "verified"
    result = shell(setup + '''
mapfile -d '' -t info < <(run_read_encode_state "$RECOVERY_STATE")
KEPT_FILE=${info[1]} RECOVERY_RECORDED=${info[3]}
restore_verified_output
''', run, kept, final, state)
    assert result.returncode == 0, result.stdout + result.stderr
    assert final.read_bytes() == b"verified encode"
    data = json.loads((run / "run.json").read_text())
    assert data["videos"] == [{"path": "videos/tape.mp4"}]


def descendants(pid):
    found = []
    try:
        children = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    except FileNotFoundError:
        return found
    for child in map(int, children):
        found.append(child)
        found.extend(descendants(child))
    return found


@pytest.mark.skipif(not all(shutil.which(t) for t in ("ffmpeg", "ffprobe", "MP4Box")),
                    reason="real encoder and chapter writer required")
@pytest.mark.parametrize("legacy_metadata", [False, True])
def test_interrupted_verification_recovers_without_tee_or_transcript(tmp_path, legacy_metadata):
    source = tmp_path / "tape.dv"
    made = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                           "color=size=720x480:rate=30000/1001", "-f", "lavfi", "-i",
                           "sine=sample_rate=48000", "-t", "1", "-c:v", "dvvideo", "-pix_fmt", "yuv411p",
                           "-threads", "1", "-c:a", "pcm_s16le", "-ac", "2", str(source)], capture_output=True, timeout=15)
    assert made.returncode == 0, made.stderr
    annotations = tmp_path / "tape.annotations"
    annotations.mkdir()
    (annotations / "chapters.txt").write_text("CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n")
    root = tmp_path / "root.unverified.dir"
    run = root / "non-ai/interrupted"
    (run / "videos").mkdir(parents=True)
    earlier = run / "videos/tape.mp4.unverified"
    earlier.write_bytes(b"earlier retained encode")
    tools = tmp_path / "tools"
    tools.mkdir()
    marker = tmp_path / "verifying"
    probe = tools / "ffprobe"
    probe.write_text('''#!/usr/bin/env python3
import os, signal, sys, time
from pathlib import Path
if "-count_packets" in sys.argv and "/videos/" in sys.argv[-1]:
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    Path(''' + repr(str(marker)) + ''').touch()
    time.sleep(30)
os.execv(''' + repr(shutil.which("ffprobe")) + ''', ["ffprobe", *sys.argv[1:]])
''')
    probe.chmod(0o755)
    args = [str(BATCH), "--source-type", "hi8", "--scale", "1", "--frame-rate", "60", "--crf", "23",
            "--audio", "aac", "--yes", "--run-id", "interrupted", str(source)]
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(root))
    proc = subprocess.Popen(args, env=dict(env, PATH=f"{tools}:{env['PATH']}"), start_new_session=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 15
        while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        assert marker.exists(), "verification did not start"
        for pid in descendants(proc.pid):
            try:
                if Path(f"/proc/{pid}/comm").read_text().strip() == "tee":
                    os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, FileNotFoundError):
                pass
        os.killpg(proc.pid, signal.SIGINT)
        proc.communicate(timeout=10)
        states = list((run / "state").glob("*.recovery.json"))
        assert len(states) == 1
        # Wait for the encoder's cleanup if the batch exited before its child.
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            data = json.loads(states[0].read_text())
            kept = Path(data["path"])
            if kept.is_file() and ".unverified." in kept.name:
                break
            time.sleep(0.02)
        assert kept.is_file() and ".unverified." in kept.name, data
        assert earlier.read_bytes() == b"earlier retained encode"
        # Logs provide no recovery hint. Only the state file names this encode.
        for log in (run / "logs").glob("*.log"):
            log.write_text("")
        reencoded = tmp_path / "encoded_again"
        encoder = tools / "ffmpeg"
        encoder.write_text('''#!/usr/bin/env python3
import os, sys
from pathlib import Path
if "-c:v" in sys.argv and "libx264" in sys.argv:
    Path(''' + repr(str(reencoded)) + ''').touch()
os.execv(''' + repr(shutil.which("ffmpeg")) + ''', ["ffmpeg", *sys.argv[1:]])
''')
        encoder.chmod(0o755)
        probe.unlink()
        fail_manifest = tmp_path / "fail_manifest_once"
        fail_manifest.touch()
        python = tools / "python3"
        python.write_text("#!" + sys.executable + '''
import os, sys
from pathlib import Path
flag = Path(''' + repr(str(fail_manifest)) + ''')
if len(sys.argv) > 4 and sys.argv[1].endswith("/run_manifest.py") and sys.argv[2] == "set" and sys.argv[4] == "videos" and flag.exists():
    flag.unlink()
    sys.exit(1)
os.execv(''' + repr(sys.executable) + ''', ["python3", *sys.argv[1:]])
''')
        python.chmod(0o755)
        resume_env = dict(env, PATH=f"{tools}:{env['PATH']}")
        failed = subprocess.run(args, env=resume_env, capture_output=True, text=True, timeout=30)
        assert failed.returncode != 0, failed.stdout + failed.stderr
        assert "Resuming verification without re-encoding:" in failed.stdout
        assert json.loads(states[0].read_text())["phase"] == "verified"
        assert (run / "videos/tape.mp4").is_file() and not kept.exists()
        assert not reencoded.exists()
        for log in (run / "logs").glob("*.log"):
            log.write_text("")
        if legacy_metadata:
            data = json.loads(states[0].read_text())
            data.pop("metadata", None)
            states[0].write_text(json.dumps(data))
        resumed = subprocess.run(args, env=resume_env, capture_output=True, text=True, timeout=30)
        assert resumed.returncode == 0, resumed.stdout + resumed.stderr
        if legacy_metadata:
            assert "Resuming verification without re-encoding:" in resumed.stdout
        else:
            assert "Already verified; completing publication:" in resumed.stdout
            assert "Resuming verification without re-encoding:" not in resumed.stdout
        assert not reencoded.exists()
        assert not states[0].exists()
        assert (run / "artifacts/tape.chapters.txt").is_file()
        records = json.loads((run / "run.json").read_text())["videos"]
        assert sum(r["path"] == "videos/tape.mp4" for r in records) == 1
        assert not any(".unverified." in r["path"] for r in records)
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.communicate()


def test_record_write_failure_still_quarantines_completed_output(tmp_path):
    output = tmp_path / "complete.mp4"
    output.write_bytes(b"completed unchecked encode")
    text = (ROOT / "video_processing/enhance_video.sh").read_text()
    body = text.split("cleanup_unverified_output() {", 1)[1].split("\n}\n", 1)[0]
    result = shell("cleanup_unverified_output() {" + body + '''
}
OUTPUT_STARTED=true OUTPUT_VERIFIED=false ENCODE_COMPLETED=true OUTPUT_FILE=$2
VPT_ENCODE_RECOVERY_STATE=$3
run_save_encode_state() { return 1; }
cleanup_unverified_output 1
''', output, tmp_path / "recovery.json")
    assert result.returncode != 0
    assert not output.exists()
    assert Path(str(output) + ".unverified").read_bytes() == b"completed unchecked encode"
    assert "[PRESERVED]" in result.stderr


@pytest.fixture
def batch_case(tmp_path):
    sources = [tmp_path / "first.dv", tmp_path / "second.dv"]
    for source in sources:
        source.write_bytes(b"source capture")
    run = tmp_path / "run"
    videos = run / "videos"
    videos.mkdir(parents=True)
    kept = videos / "first.mp4.unverified"
    kept.write_bytes(b"retained encode")
    key = hashlib.sha256(os.fsencode(sources[0].resolve())).hexdigest()
    state = run / "state" / (key + ".recovery.json")
    saved = shell('run_save_encode_state "$2" unverified "$3" "$4"', state, kept, videos / "first.mp4")
    assert saved.returncode == 0, saved.stderr
    tools = tmp_path / "tools"
    tools.mkdir()
    calls = tmp_path / "encoder_calls"
    encoder = tools / "encoder"
    encoder.write_text('''#!/bin/bash
input=$1; shift
dir=$VPT_PARENT_RUN/videos kept=
while (($#)); do
    case $1 in
        --output-dir) dir=$2; shift 2 ;;
        --verify-existing) kept=$2; shift 2 ;;
        *) shift ;;
    esac
done
stem=${input##*/}; stem=${stem%.*}
printf '%s\n' "$stem" >> "$TEST_ENCODER_CALLS"
output=${kept:-$dir/$stem.mp4}
mkdir -p -- "$dir"
[[ -n $kept ]] || printf 'new encode' > "$output"
printf 'Done! Output: %s\n' "$output"
''')
    encoder.chmod(0o755)
    env = dict(os.environ, VIDEO_PRESERVATION_ENHANCE_VIDEO=str(encoder), TEST_ENCODER_CALLS=str(calls),
               PATH=f"{tools}:{os.environ['PATH']}")
    args = [str(BATCH), "--source-type", "hi8", "--scale", "1", "--frame-rate", "60", "--crf", "23",
            "--audio", "aac", "--no-chapters", "--yes", "--run-dir", str(run)]
    return {"sources": sources, "run": run, "kept": kept, "state": state, "tools": tools,
            "calls": calls, "env": env, "args": args}


@pytest.mark.parametrize("failed_phase", ["unverified", "verified"])
def test_record_write_failure_does_not_stop_other_tapes(batch_case, failed_phase):
    c = batch_case
    wrapper = c["tools"] / "python3"
    wrapper.write_text("#!" + sys.executable + '''
import os, sys
if len(sys.argv)>4 and sys.argv[1]=="-" and sys.argv[2].endswith(".recovery.json") and sys.argv[3]==''' + repr(failed_phase) + ''' and "first.mp4" in sys.argv[4]:
    sys.exit(1)
os.execv(''' + repr(sys.executable) + ''', ["python3", *sys.argv[1:]])
''')
    wrapper.chmod(0o755)
    result = subprocess.run(c["args"] + list(map(str, c["sources"])), env=c["env"],
                            capture_output=True, text=True, timeout=15)
    assert result.returncode != 0
    assert "[FAIL]" in result.stdout and "Processed: 1 / 2 succeeded" in result.stdout
    assert "second" in c["calls"].read_text().splitlines()
    assert c["kept"].read_bytes() == b"retained encode"
    if failed_phase == "verified":
        assert f"{c['kept']} and {c['run'] / 'videos/first.mp4'}" in result.stdout


def test_completion_record_failure_does_not_stop_other_tapes(batch_case):
    c = batch_case
    marker = c["state"].with_name(c["state"].name.replace(".recovery.json", ".output"))
    marker.mkdir()
    result = subprocess.run(c["args"] + list(map(str, c["sources"])), env=c["env"],
                            capture_output=True, text=True, timeout=15)
    assert result.returncode != 0
    assert "[FAIL] Could not record the completed output" in result.stdout
    assert "Processed: 1 / 2 succeeded" in result.stdout
    assert "second" in c["calls"].read_text().splitlines()
    assert (c["run"] / "videos/first.mp4").is_file()


def test_completed_batch_cleans_state_and_reruns_without_encoding(batch_case):
    c = batch_case
    encoded = c["state"].with_name(c["state"].name.replace(".recovery.json", ".encoded"))
    encoded.write_text(str(c["kept"]) + "\n")
    args = c["args"] + list(map(str, c["sources"]))
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    assert not (c["run"] / "state").exists()
    data = json.loads((c["run"] / "run.json").read_text())
    assert data["finished"]
    assert {v["source"] for v in data["videos"] if v.get("completed")} == set(map(str, c["sources"]))
    assert "Completed from:" in (c["run"] / "run.md").read_text()
    calls = c["calls"].read_text()
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.count("[SKIP] Already completed in this run:") == 2
    assert c["calls"].read_text() == calls
    assert not (c["run"] / "state").exists()


def test_completion_manifest_failure_preserves_recovery_and_other_tapes(batch_case):
    c = batch_case
    wrapper = c["tools"] / "python3"
    wrapper.write_text("#!" + sys.executable + '''
import os, sys
if len(sys.argv) > 4 and sys.argv[2] == "record-output" and sys.argv[4].endswith("first.dv"):
    sys.exit(1)
os.execv(''' + repr(sys.executable) + ''', ["python3", *sys.argv[1:]])
''')
    wrapper.chmod(0o755)
    args = c["args"] + list(map(str, c["sources"]))
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode != 0
    assert c["state"].is_file()
    data = json.loads((c["run"] / "run.json").read_text())
    assert not data["finished"]
    completed = [v for v in data["videos"] if v.get("completed")]
    assert [v["source"] for v in completed] == [str(c["sources"][1])]
    encoded = c["state"].with_name(c["state"].name.replace(".recovery.json", ".encoded"))
    assert set((c["run"] / "state").iterdir()) == {encoded, c["state"]}
    wrapper.unlink()
    calls = c["calls"].read_text().splitlines()
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "[SKIP] Already completed in this run:" in result.stdout
    assert c["calls"].read_text().splitlines() == calls
    assert not (c["run"] / "state").exists()


def test_final_manifest_failure_can_resume_without_state_or_encoding(batch_case):
    c = batch_case
    wrapper = c["tools"] / "python3"
    wrapper.write_text("#!" + sys.executable + '''
import os, sys
if len(sys.argv) > 2 and sys.argv[2] == "finish":
    sys.exit(1)
os.execv(''' + repr(sys.executable) + ''', ["python3", *sys.argv[1:]])
''')
    wrapper.chmod(0o755)
    args = c["args"] + list(map(str, c["sources"]))
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode != 0
    assert "could not finalise run manifest" in result.stdout
    assert not json.loads((c["run"] / "run.json").read_text())["finished"]
    assert not (c["run"] / "state").exists()
    calls = c["calls"].read_text()
    wrapper.unlink()
    result = subprocess.run(args, env=c["env"], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    assert c["calls"].read_text() == calls
    assert json.loads((c["run"] / "run.json").read_text())["finished"]
    assert not (c["run"] / "state").exists()


@pytest.mark.parametrize("outcome", ["declined", "completed"])
def test_state_folder_removal_failure_is_only_a_warning(batch_case, outcome):
    c = batch_case
    if outcome == "declined":
        # Only the end-of-batch state cleanup runs for a declined source.
        (c["tools"] / "encoder").write_text("#!/bin/bash\nexit 3\n")
    rmdir = c["tools"] / "rmdir"
    rmdir.write_text("#!/bin/bash\nexit 1\n")
    rmdir.chmod(0o755)
    result = subprocess.run(c["args"] + [str(c["sources"][1])], env=c["env"],
                            capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    warning = f"[WARN] Could not remove the state folder: {c['run']}/state"
    summary = result.stdout[result.stdout.rindex(warning):]
    if outcome == "declined":
        assert result.stdout.count(warning) == 1
        assert "Processed: 0 / 1 succeeded" in summary and "Cancelled: 1" in summary
    else:
        # Once after the source's own cleanup, once at the end of the batch.
        assert result.stdout.count(warning) == 2
        assert "[OK] Completed:" in result.stdout
        assert "Processed: 1 / 1 succeeded" in summary
        data = json.loads((c["run"] / "run.json").read_text())
        assert data["finished"]
        assert [v["source"] for v in data["videos"] if v.get("completed")] == [str(c["sources"][1])]
    assert c["state"].is_file()


def test_legacy_completion_markers_are_migrated_and_cleaned(batch_case):
    c = batch_case
    final = c["run"] / "videos/first.mp4"
    c["kept"].rename(final)
    c["state"].unlink()
    for suffix in (".output", ".encoded"):
        c["state"].with_name(c["state"].name.replace(".recovery.json", suffix)).write_text(str(final) + "\n")
    unrelated = c["run"] / "state/other-tool.json"
    unrelated.write_text("keep this useful record")
    result = subprocess.run(c["args"] + [str(c["sources"][0])], env=c["env"],
                            capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr
    assert not c["calls"].exists()
    assert list((c["run"] / "state").iterdir()) == [unrelated]
    assert unrelated.read_text() == "keep this useful record"
    entry, = json.loads((c["run"] / "run.json").read_text())["videos"]
    assert entry == {"path": "videos/first.mp4", "source": str(c["sources"][0]), "completed": True}


@pytest.mark.parametrize("unavailable", [False, "directory", "filesystem"])
def test_missing_output_is_reported_and_unavailable_storage_keeps_record(batch_case, tmp_path, unavailable):
    c = batch_case
    output = tmp_path / "drive/videos"
    output.mkdir(parents=True)
    retained = output / "first.mp4.unverified"
    c["kept"].replace(retained)
    saved = shell('run_save_encode_state "$2" unverified "$3" "$4"', c["state"], retained, output / "first.mp4")
    assert saved.returncode == 0, saved.stderr
    if unavailable == "directory":
        output.parent.rename(tmp_path / "offline-drive")
    elif unavailable == "filesystem":
        retained.rename(tmp_path / "offline-retained.mp4")
        data = json.loads(c["state"].read_text())
        data["identity"][0] += 1
        c["state"].write_text(json.dumps(data))
    else:
        retained.unlink()
    result = subprocess.run(c["args"] + ["--output-dir", str(output)] + list(map(str, c["sources"])),
                            env=c["env"], capture_output=True, text=True, timeout=15)
    if unavailable:
        assert result.returncode != 0
        assert c["state"].exists()
        assert not c["calls"].exists()
        if unavailable == "directory":
            assert not output.exists()
        else:
            assert list(output.iterdir()) == []
        assert "storage" in result.stdout and "unavailable" in result.stdout
    else:
        assert result.returncode == 0, result.stdout + result.stderr
        assert "Recorded output is missing:" in result.stdout and str(retained) in result.stdout
        assert "starting a new encode" in result.stdout
        assert not c["state"].exists()


def test_external_output_manifest_has_one_entry_after_recovery(tmp_path):
    run = tmp_path / "run"
    run.mkdir()
    final = tmp_path / "external/tape.mp4"
    final.parent.mkdir()
    final.write_bytes(b"verified video")
    old = Path(str(final) + ".unverified")
    (run / "run.json").write_text(json.dumps({"videos": [
        {"path": str(final), "source": "capture"}, {"path": str(old), "verified": True}]}))
    result = shell('run_update_video_path "$2" "$3" "$4"', run, old, final)
    assert result.returncode == 0, result.stderr
    assert json.loads((run / "run.json").read_text())["videos"] == [
        {"path": str(final), "source": "capture", "verified": True}]


def test_chapter_metadata_survives_publication_state_updates(tmp_path):
    output = tmp_path / "video.mp4"
    output.write_bytes(b"verified encode")
    state = tmp_path / "recovery.json"
    chapters = tmp_path / "video.chapters.txt"
    chapters.write_text("CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n")
    result = shell('run_save_encode_state "$2" verified "$3" "$3" "" "$4" 0.5 true', state, output, chapters)
    assert result.returncode == 0, result.stderr
    result = shell('run_save_encode_state "$2" verified "$3" "$3"\nrun_read_encode_metadata "$2"', state, output)
    assert result.returncode == 0, result.stderr
    assert result.stdout.split("\0") == [str(chapters), "0.5", "true", "available", ""]


@pytest.fixture(scope="module")
def recheck_source(tmp_path_factory):
    if not all(shutil.which(t) for t in ("ffmpeg", "ffprobe")):
        pytest.skip("ffmpeg and ffprobe are required")
    source = tmp_path_factory.mktemp("recheck_source") / "tape.dv"
    result = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                             "color=size=720x480:rate=30000/1001", "-f", "lavfi", "-i",
                             "sine=sample_rate=48000", "-t", "1", "-c:v", "dvvideo", "-pix_fmt", "yuv411p",
                             "-threads", "1", "-c:a", "pcm_s16le", "-ac", "2", str(source)],
                            capture_output=True, timeout=15)
    assert result.returncode == 0, result.stderr
    return source


@pytest.mark.parametrize("location, damaged", [("normal", True), ("normal", False),
                                               (".unverified", True), (".unverified.20261105_120000", True)])
def test_batch_recheck_quarantines_only_a_failed_normal_output(recheck_source, tmp_path, location, damaged):
    source = tmp_path / "tape.dv"
    shutil.copy2(recheck_source, source)
    run = tmp_path / "run"
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "root"))
    args = [str(BATCH), "--source-type", "hi8", "--scale", "1", "--frame-rate", "60", "--crf", "23",
            "--audio", "aac", "--no-chapters", "--yes", "--run-dir", str(run), str(source)]
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stdout + result.stderr
    final = run / "videos/tape.mp4"
    current = final
    if location != "normal":
        current = Path(str(final) + location)
        final.rename(current)
    key = hashlib.sha256(os.fsencode(source.resolve())).hexdigest()
    state = run / "state" / (key + ".recovery.json")
    saved = shell('run_save_encode_state "$2" unverified "$3" "$4"', state, current, final)
    assert saved.returncode == 0, saved.stderr
    (run / "state" / (key + ".output")).unlink(missing_ok=True)
    manifest = run / "run.json"
    data = json.loads(manifest.read_text())
    data["finished"] = None
    manifest.write_text(json.dumps(data))
    earlier = None
    if location == "normal":
        earlier = Path(str(final) + ".unverified")
        earlier.write_bytes(b"earlier retained output")
    if damaged:
        shortened = tmp_path / "shortened.mp4"
        result = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(current),
                                 "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-t", "0.5", str(shortened)],
                                capture_output=True, timeout=15)
        assert result.returncode == 0, result.stderr
        shortened.replace(current)
    before = current.read_bytes()
    tools = tmp_path / "tools"
    tools.mkdir()
    reencoded = tmp_path / "encoded_again"
    encoder = tools / "ffmpeg"
    encoder.write_text("#!" + sys.executable + '''
import os, sys
from pathlib import Path
if "-c:v" in sys.argv and "libx264" in sys.argv:
    Path(''' + repr(str(reencoded)) + ''').touch()
os.execv(''' + repr(shutil.which("ffmpeg")) + ''', ["ffmpeg", *sys.argv[1:]])
''')
    encoder.chmod(0o755)
    result = subprocess.run(args, env=dict(env, PATH=f"{tools}:{env['PATH']}"),
                            capture_output=True, text=True, timeout=30)
    assert "Resuming verification without re-encoding:" in result.stdout
    assert not reencoded.exists()
    assert source.read_bytes() == recheck_source.read_bytes()
    if earlier:
        assert earlier.read_bytes() == b"earlier retained output"
    if damaged:
        assert result.returncode != 0
        assert "Frame-count verification failed" in result.stdout
        assert not final.exists()
        record = json.loads(state.read_text())
        kept = Path(record["path"])
        assert record["phase"] == "unverified"
        assert kept.read_bytes() == before
        assert f"The kept encode is at: {kept}" in result.stdout
        assert f"The kept encode is unchanged: {final}" not in result.stdout
        if location == "normal":
            assert kept != earlier and ".unverified." in kept.name
        else:
            assert kept == current
        assert not (run / "state" / (key + ".output")).exists()
        assert json.loads(manifest.read_text())["finished"] is None
    else:
        assert result.returncode == 0, result.stdout + result.stderr
        assert final.read_bytes() == before
        assert not state.exists()


def test_verify_existing_refuses_the_source_capture(recheck_source, tmp_path):
    source = tmp_path / "tape.dv"
    shutil.copy2(recheck_source, source)
    result = subprocess.run([str(ROOT / "video_processing/enhance_video.sh"), str(source),
                             "--profile", "hi8dv", "--scale", "1", "--audio", "aac", "--yes",
                             "--run-dir", str(tmp_path / "run"), "--verify-existing", str(source)],
                            capture_output=True, text=True, timeout=15)
    assert result.returncode != 0
    assert "must differ from the source" in result.stdout + result.stderr
    assert source.read_bytes() == recheck_source.read_bytes()


@pytest.fixture(scope="module")
def manual_recheck_output(recheck_source):
    run = recheck_source.parent / "manual-setup"
    result = subprocess.run([str(ROOT / "video_processing/enhance_video.sh"), str(recheck_source),
                             "--profile", "hi8dv", "--scale", "1", "--60fps", "--audio", "aac", "--crf", "23",
                             "--preset", "ultrafast", "--threads", "1", "--yes", "--run-dir", str(run)],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stdout + result.stderr
    return run / "videos/tape.mp4"


@pytest.mark.parametrize("failure, managed", [("damaged", False), ("options", False),
                                               ("capture", False), ("interrupt", False), ("interrupt", True)])
def test_recheck_failure_respects_batch_ownership(recheck_source, manual_recheck_output, tmp_path, failure, managed):
    source = tmp_path / "source.dv"
    shutil.copy2(recheck_source, source)
    candidate = tmp_path / ("candidate.dv" if failure == "capture" else "candidate.mp4")
    shutil.copy2(recheck_source if failure == "capture" else manual_recheck_output, candidate)
    if failure == "damaged":
        shortened = tmp_path / "shortened.mp4"
        result = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(candidate),
                                 "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-t", "0.5", str(shortened)],
                                capture_output=True, timeout=15)
        assert result.returncode == 0, result.stderr
        shortened.replace(candidate)
    before = candidate.read_bytes()
    env = dict(os.environ)
    for key in ("VPT_ENCODE_RECOVERY_STATE", "VPT_ENCODE_RECOVERY_OUTPUT", "VPT_PARENT_RUN"):
        env.pop(key, None)
    state = tmp_path / "recovery.json"
    if managed:
        env.update(VPT_ENCODE_RECOVERY_STATE=str(state), VPT_ENCODE_RECOVERY_OUTPUT=str(candidate))
    args = [str(ROOT / "video_processing/enhance_video.sh"), str(source), "--profile", "hi8dv",
            "--scale", "2" if failure == "options" else "1", "--60fps", "--audio", "aac", "--crf", "23",
            "--yes", "--run-dir", str(tmp_path / "run"), "--verify-existing", str(candidate)]
    if failure == "interrupt":
        tools = tmp_path / "tools"
        tools.mkdir()
        marker = tmp_path / "counting"
        probe = tools / "ffprobe"
        probe.write_text("#!" + sys.executable + '''
import os, signal, sys, time
from pathlib import Path
if "-count_packets" in sys.argv and sys.argv[-1] == ''' + repr(str(candidate)) + ''':
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    Path(''' + repr(str(marker)) + ''').touch()
    time.sleep(30)
os.execv(''' + repr(shutil.which("ffprobe")) + ''', ["ffprobe", *sys.argv[1:]])
''')
        probe.chmod(0o755)
        env["PATH"] = f"{tools}:{env['PATH']}"
        proc = subprocess.Popen(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            assert marker.exists(), "verification did not start"
            os.killpg(proc.pid, signal.SIGINT)
            proc.communicate(timeout=5)
            assert proc.returncode == 130
        finally:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.communicate()
    else:
        result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=15)
        assert result.returncode != 0, result.stdout + result.stderr
        assert "[ERROR]" in result.stdout + result.stderr
    if managed:
        assert not candidate.exists()
        kept = Path(json.loads(state.read_text())["path"])
        assert kept.read_bytes() == before
    else:
        assert candidate.read_bytes() == before
        assert not list(tmp_path.glob("candidate.*.unverified*"))
        assert not state.exists()
    assert source.read_bytes() == recheck_source.read_bytes()
