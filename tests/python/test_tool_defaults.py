"""General tools default to what suits any recording, and ask only for what
cannot be read: where the recordings are, and a tape's source type."""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
VP = ROOT / "video_processing"


def run(*args, env=None, timeout=60):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True,
                          stdin=subprocess.DEVNULL, timeout=timeout,
                          env=dict(os.environ, **(env or {})))


def kind_of(root):
    """cap_kind_of_root as the daily tools call it."""
    return subprocess.run(
        ["bash", "-c", 'source "$1/lib/capture_grouping.sh" && cap_kind_of_root "$2"',
         "test", str(ROOT), str(root)], capture_output=True, text=True, timeout=30)


def tree(base, files):
    for rel in files:
        path = base / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
    return base


@pytest.mark.parametrize("files, kind", [
    (["20200101/dv.120000.avi"], "dv"),
    (["20200101_Beach/tape-07_2004.01.07_14-23-11.dv"], "dv"),
    (["20200101/sony.20200101-120000.00001.MTS"], "avchd"),
    (["20200101/00001.mts"], "avchd"),
    (["20200101/sony.20200101-120000.00001.MTS",
      "20200102/.in-progress-dv.120000.avi"], "avchd"),
])
def test_a_tree_s_kind_is_read_from_its_day_directories(tmp_path, files, kind):
    result = kind_of(tree(tmp_path / "root", files))
    assert (result.returncode, result.stdout) == (0, kind + "\n"), result.stderr


def test_linked_day_directories_are_read_as_the_sweep_reads_them(tmp_path):
    # The sweep and the audit follow links with find -L; the kind must too.
    tree(tmp_path / "elsewhere", ["20200101/dv.120000.avi"])
    root = tmp_path / "root"
    root.mkdir()
    (root / "20200101").symlink_to(tmp_path / "elsewhere/20200101")
    result = kind_of(root)
    assert (result.returncode, result.stdout) == (0, "dv\n"), result.stderr


@pytest.mark.parametrize("files, message", [
    (["20200101/dv.120000.avi", "20200102/sony.20200102-120000.00001.MTS"],
     "holds both AVCHD clips and DV captures"),
    (["20200101/notes.txt", "dv.120000.avi"], "no AVCHD clips or DV captures"),
])
def test_an_unclear_tree_asks_for_kind(tmp_path, files, message):
    result = kind_of(tree(tmp_path / "root", files))
    assert result.returncode == 1
    assert message in result.stderr and "give --kind" in result.stderr


def test_a_missing_root_is_named(tmp_path):
    result = kind_of(tmp_path / "absent")
    assert result.returncode == 1
    assert f"input root is not a directory: {tmp_path / 'absent'}" in result.stderr


@pytest.mark.parametrize("tool", ["build_daily_distributions.sh", "check_daily_distribution.sh"])
def test_daily_tools_need_the_input_root_but_not_the_kind(tmp_path, tool):
    env = {"VIDEO_PRESERVATION_ROOT": str(tmp_path / "vp")}
    missing = run(VP / tool, env=env)
    assert missing.returncode == 2 and "--input-root DIR is required" in missing.stderr
    mixed = tree(tmp_path / "mixed", ["20200101/dv.120000.avi",
                                      "20200102/sony.20200102-120000.00001.MTS"])
    unclear = run(VP / tool, "--input-root", mixed, env=env)
    assert unclear.returncode == 2 and "give --kind" in unclear.stderr
    assert "Try '" in unclear.stderr


def test_the_sweep_reads_the_kind_from_the_tree(tmp_path):
    root = tree(tmp_path / "days", ["20200101/sony.20200101-120000.00001.MTS"])
    result = run(VP / "build_daily_distributions.sh", "--input-root", root, "--no-probe",
                 env={"VIDEO_PRESERVATION_ROOT": str(tmp_path / "vp")})
    assert result.returncode == 0, result.stdout + result.stderr
    assert "Daily distribution sweep (--kind avchd)" in result.stdout + result.stderr


@pytest.mark.parametrize("args, message", [
    ([], "--source DIR is required"),
    (["--source", "/tmp"], "--target DIR is required"),
])
def test_avchd_links_need_both_folders(args, message):
    result = run(VP / "sony_avchd_by_day.sh", *args)
    assert result.returncode == 2 and message in result.stderr


def test_contact_sheets_need_the_stream_folder():
    result = run(VP / "sony_day_contact_sheets.sh")
    assert result.returncode == 2 and "--stream-dir DIR is required" in result.stderr


@pytest.fixture
def stub_enhance(tmp_path):
    """Stands in for enhance_video.sh: records its arguments and fails."""
    record = tmp_path / "args.txt"
    stub = tmp_path / "enhance_stub.sh"
    stub.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{record}"\nexit 1\n')
    stub.chmod(0o755)
    return stub, record


FIXTURE = ROOT / "tests/fixtures/generated/ntsc.dv"


@pytest.mark.skipif(not FIXTURE.exists(), reason="run tests/fixtures/generate_fixtures.sh")
def test_batch_needs_only_the_source_type(tmp_path, stub_enhance):
    stub, record = stub_enhance
    source = tmp_path / "tape.dv"
    shutil.copy(FIXTURE, source)
    env = {"VIDEO_PRESERVATION_ROOT": str(tmp_path / "vp"),
           "VIDEO_PRESERVATION_ENHANCE_VIDEO": str(stub)}
    missing = run(VP / "batch_enhance_video.sh", source, env=env)
    assert missing.returncode == 2 and "--source-type is required" in missing.stderr
    run(VP / "batch_enhance_video.sh", "--source-type", "hi8", "--no-chapters", "--yes",
        source, env=env)
    args = record.read_text().split()
    for option, value in (("--profile", "hi8dv"), ("--scale", "1"), ("--crf", "20"),
                          ("--audio", "aac")):
        assert args[args.index(option) + 1] == value, args
    assert "--mode0" not in args, "the default is field rate"
