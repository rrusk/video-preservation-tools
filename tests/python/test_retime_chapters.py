"""retime_chapters.py must edit only what it was asked to, and never leave the
TSV and chapters.txt disagreeing.

Both properties were regressions found in review: the tool used to reformat
every row as %.6f, so a one-mark edit produced a whole-file diff and hid the
actual change; and it wrote the TSV before rendering chapters.txt, so a failure
in between left the pair inconsistent.
"""
from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "chapters" / "retime_chapters.py"
FIXTURE = ROOT / "tests" / "fixtures" / "generated" / "ntsc.dv"

SPEC = importlib.util.spec_from_file_location("retime_chapters", TOOL)
RC = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RC)

# Frame-exact on the NTSC DV grid, with chapter 1 written in an unusual but
# exactly equal form: 0.1001 is frame 3, and must survive untouched.
ORIGINAL = ("dv_secs\ttc\ttitle\n"
            "0.1001\t00:00:00.100\tOne\n"
            "0.400400\t00:00:00.400\tTwo\n"
            "0.700700\t00:00:00.701\tThree\n")


@pytest.fixture
def workspace(tmp_path):
    if not FIXTURE.exists():
        pytest.skip("fixtures not generated")
    media = tmp_path / "ntsc.dv"
    shutil.copy(FIXTURE, media)
    annotations = tmp_path / "ntsc.annotations"
    annotations.mkdir()
    (annotations / "chapters_raw.tsv").write_text(ORIGINAL, encoding="utf-8")
    return media, annotations


def run(media, *args):
    return subprocess.run([sys.executable, str(TOOL), str(media), *args],
                          capture_output=True, text=True, timeout=120)


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_only_the_selected_row_changes(workspace):
    media, annotations = workspace
    result = run(media, "--set", "3=0:00:00.734", "--apply")
    assert result.returncode == 0, result.stderr

    before = ORIGINAL.splitlines()
    after = (annotations / "chapters_raw.tsv").read_text(encoding="utf-8").splitlines()
    assert len(before) == len(after)
    differing = [i for i, (b, a) in enumerate(zip(before, after)) if b != a]
    assert differing == [3], f"expected only row 3 to change, got lines {differing}"


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_untouched_timestamp_strings_are_byte_identical(workspace):
    media, annotations = workspace
    assert run(media, "--set", "3=0:00:00.734", "--apply").returncode == 0
    text = (annotations / "chapters_raw.tsv").read_text(encoding="utf-8")
    assert "0.1001\t" in text, "an equal-but-differently-written value was reformatted"
    assert "0.400400\t" in text


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_chapters_txt_is_regenerated(workspace):
    media, annotations = workspace
    assert run(media, "--set", "3=0:00:00.734", "--apply").returncode == 0
    txt = (annotations / "chapters.txt").read_text(encoding="utf-8")
    assert "CHAPTER03=00:00:00.734" in txt
    assert "CHAPTER01NAME=One" in txt


def test_a_failure_leaves_the_pair_untouched(tmp_path, monkeypatch):
    """Neither output may be replaced if producing the other fails."""
    raw = tmp_path / "chapters_raw.tsv"
    txt = tmp_path / "chapters.txt"
    raw.write_text(ORIGINAL, encoding="utf-8")
    txt.write_text("CHAPTER01=00:00:00.100\nCHAPTER01NAME=One\n", encoding="utf-8")

    rows = [[0.1001, "One", "0.1001", "00:00:00.100"]]

    def explode(_rows):
        raise RuntimeError("rendering chapters.txt failed")

    monkeypatch.setattr(RC, "render_txt", explode)
    with pytest.raises(RuntimeError):
        RC.write_set(str(raw), str(txt), "dv_secs\ttc\ttitle", rows)

    assert raw.read_text(encoding="utf-8") == ORIGINAL, \
        "the TSV was replaced even though the pair could not be completed"
    assert txt.read_text(encoding="utf-8").startswith("CHAPTER01=")


def test_publish_preserves_an_existing_mode(tmp_path):
    target = tmp_path / "chapters_raw.tsv"
    target.write_text(ORIGINAL, encoding="utf-8")
    os.chmod(target, 0o640)
    RC.publish(str(target), "replaced\n")
    assert target.read_text(encoding="utf-8") == "replaced\n"
    assert os.stat(target).st_mode & 0o777 == 0o640, \
        "a staged file published at 0600 would make an annotation unreadable"


# The frame-exactness guard must not refuse a row that --set is replacing: the
# guard exists so arithmetic is never carried forward on an off-grid value, and
# a discarded value carries nothing forward. Equally it must still refuse a row
# that is off-grid and *not* being replaced.
OFF_GRID = ("dv_secs\ttc\ttitle\n"
            "0.100100\t00:00:00.100\tOne\n"
            "0.477127\t00:00:00.477\tTwo\n"        # not on a frame boundary
            "0.700700\t00:00:00.701\tThree\n")


@pytest.fixture
def off_grid_workspace(tmp_path):
    if not FIXTURE.exists():
        pytest.skip("fixtures not generated")
    media = tmp_path / "ntsc.dv"
    shutil.copy(FIXTURE, media)
    annotations = tmp_path / "ntsc.annotations"
    annotations.mkdir()
    (annotations / "chapters_raw.tsv").write_text(OFF_GRID, encoding="utf-8")
    return media, annotations


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_setting_a_targeted_off_grid_row_succeeds(off_grid_workspace):
    media, annotations = off_grid_workspace
    result = run(media, "--set", "2=0:00:00.467", "--apply")
    assert result.returncode == 0, result.stderr
    rows = (annotations / "chapters_raw.tsv").read_text(encoding="utf-8").splitlines()
    assert rows[2].startswith("0.467"), rows[2]


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_an_untargeted_off_grid_row_is_still_refused(off_grid_workspace):
    media, annotations = off_grid_workspace
    result = run(media, "--set", "3=0:00:00.734", "--apply")
    assert result.returncode != 0
    assert "not on a frame boundary" in result.stdout + result.stderr
    assert (annotations / "chapters_raw.tsv").read_text(encoding="utf-8") == OFF_GRID


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
@pytest.mark.parametrize("form", ["2", "+2", " 2"])
def test_accepted_chapter_number_forms_behave_consistently(off_grid_workspace, form):
    """Any spelling the parser accepts must also exempt that row, or the guard
    refuses the row the caller is replacing."""
    media, _ = off_grid_workspace
    result = run(media, "--set", f"{form}=0:00:00.467", "--apply")
    assert result.returncode == 0, f"{form!r}: {result.stdout}{result.stderr}"


def test_a_chapter_given_twice_is_rejected():
    with pytest.raises(SystemExit):
        RC.parse_set(["2=0:00:01.000", "2=0:00:02.000"], 5)
