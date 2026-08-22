"""batch_denoise_dvd_mpg.sh hands its settings to enhance_video.sh, and trusts a
completion record only when the record was made with the same settings."""
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "video_processing/batch_denoise_dvd_mpg.sh"
FIXTURE = ROOT / "tests/fixtures/generated/interlaced.mpg"

pytestmark = pytest.mark.skipif(
    not FIXTURE.exists() or shutil.which("ffprobe") is None,
    reason="needs ffprobe and tests/fixtures/generate_fixtures.sh")


@pytest.fixture
def batch(tmp_path):
    """One reviewed MPG, and an enhance_video.sh stand-in that records its
    arguments and fails, so nothing is encoded."""
    inputs = (tmp_path / "dvds").resolve()
    inputs.mkdir()
    source = inputs / "tape_trimmed.mpg"
    shutil.copy(FIXTURE, source)
    annotations = inputs / "tape_trimmed.annotations"
    annotations.mkdir()
    (annotations / "chapters.txt").write_text("CHAPTER01=00:00:00.000\nCHAPTER01NAME=Start\n")
    record = tmp_path / "args.txt"
    stub = tmp_path / "enhance_stub.sh"
    stub.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{record}"\nexit 1\n')
    stub.chmod(0o755)
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "vp"),
               VIDEO_PRESERVATION_ENHANCE_VIDEO=str(stub))

    def run(*options):
        return subprocess.run([str(TOOL), *options, str(inputs)], capture_output=True,
                              text=True, stdin=subprocess.DEVNULL, timeout=120, env=env)

    def passed():
        return record.read_text().splitlines()

    return run, passed, source, tmp_path


def value_after(args, option):
    return args[args.index(option) + 1]


def test_the_defaults_reach_enhance_video(batch):
    run, passed, source, _ = batch
    result = run("--yes")
    assert result.returncode == 1, result.stdout + result.stderr
    args = passed()
    assert args[0] == str(source)
    assert not args[1].isdigit(), "no --mask given, so the profile's own mask applies"
    assert (value_after(args, "--profile"), value_after(args, "--scale"),
            value_after(args, "--crf"), value_after(args, "--audio")) == ("balanced", "1", "23", "aac")
    assert "--60fps" in args and "--mode0" not in args
    assert "Settings        : scale 1, field rate (~60 fps), CRF 23, AAC, bottom mask the profile's" \
        in result.stdout


def test_every_option_reaches_enhance_video(batch):
    run, passed, source, _ = batch
    result = run("--yes", "--profile", "aggressive", "--scale", "2", "--frame-rate", "30",
                 "--crf", "20", "--mask", "6")
    assert result.returncode == 1, result.stdout + result.stderr
    args = passed()
    assert args[:2] == [str(source), "6"], "enhance_video.sh takes the mask after the input"
    assert (value_after(args, "--profile"), value_after(args, "--scale"),
            value_after(args, "--crf")) == ("aggressive", "2", "20")
    assert "--mode0" in args and "--60fps" not in args
    assert "Profile         : aggressive for every file (--profile)" in result.stdout
    assert "Settings        : scale 2, frame rate (~30 fps), CRF 20, AAC, bottom mask 6 px" \
        in result.stdout


@pytest.mark.parametrize("option, value, message", [
    ("--profile", "hi8dv", "--profile must be balanced, dvd_hq, aggressive, halo, dv, or none, not 'hi8dv'"),
    ("--scale", "3", "--scale must be '1' or '2', not '3'"),
    ("--frame-rate", "25", "--frame-rate must be '30' or '60', not '25'"),
    ("--crf", "52", "--crf requires an integer from 0 through 51, not '52'"),
    ("--mask", "x", "--mask requires a non-negative integer, not 'x'"),
])
def test_a_bad_setting_is_a_usage_error(batch, option, value, message):
    run, *_ = batch
    result = run("--dry-run", option, value)
    assert result.returncode == 2
    assert message in result.stderr and "Try '" in result.stderr


def test_a_completed_record_is_trusted_only_with_the_same_settings(batch):
    run, _, source, tmp_path = batch
    run_dir = tmp_path / "run"
    output = tmp_path / "tape.mp4"
    output.write_text("encoded\n")
    chapters = source.with_suffix(".annotations") / "chapters.txt"
    records = run_dir / "state/dvd_mpg_batch_records"
    records.mkdir(parents=True)
    stat = source.stat()
    (records / "tape_trimmed.json").write_text(json.dumps({
        "schema_version": 1, "status": "complete", "input": str(source),
        "input_size": stat.st_size, "input_mtime": int(stat.st_mtime),
        "chapters": str(chapters),
        "chapters_sha256": hashlib.sha256(chapters.read_bytes()).hexdigest(),
        "output": str(output), "profile": "balanced",
        "policy": "balanced scale=1 fps=60 crf=23 audio=aac chapter_keyframes=all",
    }))
    same = run("--dry-run", "--run-dir", str(run_dir))
    assert same.returncode == 0, same.stdout + same.stderr
    assert "SKIP tape_trimmed.mpg" in same.stdout
    changed = run("--dry-run", "--run-dir", str(run_dir), "--crf", "20")
    assert changed.returncode == 0, changed.stdout + changed.stderr
    assert "SKIP" not in changed.stdout
    assert "would encode, force chapter keyframes, and embed chapters" in changed.stdout


def test_a_named_run_started_with_other_settings_is_refused_before_anything_is_written(batch):
    run, _, _, tmp_path = batch
    run_dir = (tmp_path / "run").resolve()
    first = run("--yes", "--run-dir", str(run_dir))
    assert first.returncode == 1, first.stdout + first.stderr
    manifest = run_dir / "run.json"
    before = manifest.read_bytes()
    same = run("--dry-run", "--run-dir", str(run_dir))
    assert same.returncode == 0, same.stdout + same.stderr
    for mode in ("--dry-run", "--yes"):
        changed = run(mode, "--run-dir", str(run_dir), "--crf", "20")
        assert changed.returncode == 1, changed.stdout + changed.stderr
        assert f"--run-dir {run_dir} was started with other settings" in changed.stderr
        assert ("policy: the run has 'scale=1 fps=60 crf=23 audio=aac', "
                "this command 'scale=1 fps=60 crf=20 audio=aac'") in changed.stderr
        assert "DVD MPG batch plan" not in changed.stdout
    assert manifest.read_bytes() == before
