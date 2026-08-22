"""Bad input paths and probe failures must explain why enhancement stopped,
and a settings name must say only what the settings were."""
import os
import re
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "video_processing/enhance_video.sh"


@pytest.fixture(autouse=True)
def dependencies():
    for tool in ("ffmpeg", "ffprobe", "bc", "awk"):
        if not shutil.which(tool):
            pytest.skip(f"{tool} is required")


def enhance(tmp_path, source, *args, tools=None):
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "preservation"))
    if tools:
        env["PATH"] = f"{tools}:{env['PATH']}"
    return subprocess.run(
        [str(TOOL), str(source), "8", "--profile", "vhsdv_composite",
         "--crf", "23", *map(str, args)],
        cwd=tmp_path, env=env, stdin=subprocess.DEVNULL,
        capture_output=True, text=True, timeout=30,
    )


@pytest.mark.parametrize("first", ["--test", "--frobnicate"])
def test_option_before_input_says_the_video_comes_first(tmp_path, first):
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "preservation"))
    result = subprocess.run(
        [str(TOOL), first, "capture.dv", "8"], cwd=tmp_path, env=env,
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 2
    assert f"The video file must come first, before any option (got {first})" in result.stderr
    assert "Usage: enhance_video.sh <source_video> [mask_pixels] [options]" in result.stderr
    assert not (tmp_path / "preservation").exists()


@pytest.mark.parametrize("absolute", [False, True])
def test_missing_input_reports_path_and_working_directory(tmp_path, absolute):
    source = tmp_path / "missing.dv" if absolute else Path("missing.dv")
    result = enhance(tmp_path, source)
    assert result.returncode != 0
    assert f"Input file not found: {source}" in result.stderr
    assert f"Working directory: {tmp_path}" in result.stderr
    if not absolute:
        assert "Relative input paths are resolved from this directory" in result.stderr
        assert "full path" in result.stderr
    assert not (tmp_path / "preservation").exists()


def test_repeated_directory_suggests_existing_local_file_without_using_it(tmp_path):
    name = "capture 'one' $part.dv"
    local = tmp_path / name
    local.write_bytes(b"the local capture must not be processed automatically")
    result = enhance(tmp_path, Path(tmp_path.name) / name)
    assert result.returncode != 0
    assert "Input file not found" in result.stderr
    suggestion = result.stderr.split("Use this input path: ", 1)[1].strip()
    assert shlex.split(suggestion) == ["./" + name]
    assert "Probing source" not in result.stdout
    assert local.read_bytes() == b"the local capture must not be processed automatically"
    assert not (tmp_path / "preservation").exists()


def test_directory_is_not_a_video_input(tmp_path):
    source = tmp_path / "directory.dv"
    source.mkdir()
    result = enhance(tmp_path, source)
    assert result.returncode != 0
    assert f"Input path is not a regular file: {source}" in result.stderr
    assert not (tmp_path / "preservation").exists()


@pytest.mark.skipif(os.geteuid() == 0, reason="root can read mode-000 files")
def test_unreadable_input_is_reported_before_probing(tmp_path):
    source = tmp_path / "unreadable.dv"
    source.write_bytes(b"unreadable capture")
    source.chmod(0)
    try:
        result = enhance(tmp_path, source)
    finally:
        source.chmod(0o600)
    assert result.returncode != 0
    assert f"Input file is not readable: {source}" in result.stderr
    assert "Probing source" not in result.stdout
    assert not (tmp_path / "preservation").exists()


def test_invalid_media_preserves_ffprobe_error_and_adds_context(tmp_path):
    source = tmp_path / "invalid.mkv"
    source.write_text("This is not a video file.\n")
    result = enhance(tmp_path, source)
    assert result.returncode != 0
    assert "Invalid data found when processing input" in result.stderr
    assert "ffprobe failed while reading the video codec" in result.stderr
    assert f"Input file: {source}" in result.stderr
    assert f"Working directory: {tmp_path}" in result.stderr
    assert not (tmp_path / "preservation").exists()


def test_audio_only_input_explains_that_video_is_missing(tmp_path):
    source = tmp_path / "sound.wav"
    result = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=duration=0.1",
         str(source)], capture_output=True, text=True, timeout=10,
    )
    assert result.returncode == 0, result.stderr
    result = enhance(tmp_path, source)
    assert result.returncode != 0
    assert f"No video stream found in input file: {source}" in result.stderr
    assert "Choose a video file" in result.stderr
    assert "ffprobe failed" not in result.stderr
    assert not (tmp_path / "preservation").exists()


@pytest.fixture(scope="module")
def capture(tmp_path_factory):
    if not shutil.which("ffmpeg"):
        pytest.skip("ffmpeg is required")
    source = tmp_path_factory.mktemp("enhance_input") / "capture.dv"
    result = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
         "color=size=720x480:rate=30000/1001", "-f", "lavfi", "-i",
         "sine=sample_rate=48000", "-t", "1.001", "-c:v", "dvvideo",
         "-pix_fmt", "yuv411p", "-threads", "1", "-c:a", "pcm_s16le", "-ac", "2", str(source)],
        capture_output=True, text=True, timeout=10,
    )
    assert result.returncode == 0, result.stderr
    return source


@pytest.mark.parametrize("field, description", [
    ("stream=width", "the video width"),
    ("format=duration", "the container duration"),
])
def test_later_probe_failure_is_also_explained(tmp_path, capture, field, description):
    tools = tmp_path / "tools"
    tools.mkdir()
    probe = tools / "ffprobe"
    probe.write_text(
        '#!/bin/sh\nfor arg do\n'
        # Force the duration fallback when testing a container probe failure.
        f'  if [ "$arg" = stream=duration ] && [ {shlex.quote(field)} = format=duration ]; then\n'
        '    exit 0\n  fi\n'
        f'  if [ "$arg" = {shlex.quote(field)} ]; then\n'
        '    echo "simulated probe read failure" >&2\n    exit 7\n  fi\ndone\n'
        f'exec {shlex.quote(shutil.which("ffprobe"))} "$@"\n'
    )
    probe.chmod(0o755)
    result = enhance(tmp_path, capture, tools=tools)
    assert result.returncode != 0
    assert "simulated probe read failure" in result.stderr
    assert f"ffprobe failed while reading {description}" in result.stderr
    assert f"Input file: {capture}" in result.stderr
    assert not (tmp_path / "preservation").exists()


def test_valid_relative_symlink_still_encodes(tmp_path, capture):
    source = tmp_path / "capture with spaces.dv"
    source.symlink_to(capture)
    result = enhance(tmp_path, source.name, "--yes", "--preset", "ultrafast", "--threads", "1")
    assert result.returncode == 0, result.stdout + result.stderr
    outputs = list((tmp_path / "preservation").glob("non-ai/*/videos/*.mp4"))
    assert len(outputs) == 1 and outputs[0].stat().st_size > 0
    assert source.is_symlink() and source.resolve() == capture


def plan(tmp_path, source, *options):
    """The preflight summary for these options; declining it encodes nothing."""
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "preservation"))
    result = subprocess.run(
        [str(TOOL), str(source), *options], cwd=tmp_path,
        env=env, input="n\n", capture_output=True, text=True, timeout=60,
    )
    assert not list((tmp_path / "preservation").glob("non-ai/*/videos/*"))
    return result.stdout + result.stderr


@pytest.mark.parametrize("options, pattern", [
    ([], r"capture_60fps_crf20_mask8_\d{8}_\d{6}\.mp4"),
    (["--profile", "vhsdv_composite"],
     r"capture_vhsdv_composite_60fps_crf20_mask8_\d{8}_\d{6}\.mp4"),
    (["--test"], r"capture_60fps_crf20_mask8_TEST\.mp4"),
])
def test_settings_name_shows_a_profile_only_when_one_is_applied(tmp_path, capture, options, pattern):
    output = plan(tmp_path, capture, "8", *options, "--settings-in-name")
    names = [Path(line.split(":", 1)[1].strip()).name
             for line in output.splitlines() if line.startswith("Output File:")]
    assert len(names) == 1, output
    assert re.fullmatch(pattern, names[0]), names[0]


@pytest.mark.parametrize("options, mask", [
    ([], 0),
    (["--profile", "dv"], 0),
    (["--profile", "hi8dv"], 8),
    (["--profile", "balanced"], 8),
])
def test_bottom_mask_is_applied_only_for_a_tape_profile(tmp_path, capture, options, mask):
    output = plan(tmp_path, capture, *options)
    assert f"Bottom mask:   {mask} px  (profile default" in output, output


@pytest.mark.parametrize("options, audio, container", [
    ([], "AAC 192 kb/s (converted from pcm_s16le)", "MP4"),
    (["--audio", "aac"], "AAC 192 kb/s (converted from pcm_s16le)", "MP4"),
    (["--audio", "pcm"], "pcm_s16le copied bit-for-bit", "MKV"),
])
def test_audio_defaults_to_aac_and_pcm_keeps_pcm_in_mkv(tmp_path, capture, options, audio, container):
    output = plan(tmp_path, capture, *options)
    assert f"Audio:       {audio}" in output, output
    assert f"Container:   {container}" in output, output


@pytest.mark.parametrize("options, message", [
    (["--audio", "flac"], "--audio requires 'aac' or 'pcm', not 'flac'."),
    (["--audio"], "--audio requires 'aac' or 'pcm'."),
])
def test_audio_choice_is_checked(tmp_path, capture, options, message):
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "preservation"))
    result = subprocess.run([str(TOOL), str(capture), *options], cwd=tmp_path, env=env,
                            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
    assert result.returncode == 2
    assert message in result.stderr
    assert "Try 'enhance_video.sh --help'" in result.stderr
    assert not (tmp_path / "preservation").exists()


def test_pcm_is_refused_for_sound_that_is_not_pcm(tmp_path):
    source = tmp_path / "aac_sound.mp4"
    made = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=320x240:rate=25",
         "-f", "lavfi", "-i", "sine", "-t", "0.5", "-c:v", "mpeg4", "-c:a", "aac", str(source)],
        capture_output=True, text=True, timeout=10,
    )
    assert made.returncode == 0, made.stderr
    env = dict(os.environ, VIDEO_PRESERVATION_ROOT=str(tmp_path / "preservation"))
    result = subprocess.run([str(TOOL), str(source), "--audio", "pcm", "--yes"], cwd=tmp_path,
                            env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                            timeout=60)
    assert result.returncode == 1
    assert "--audio pcm keeps PCM sound, and this source's sound is aac." in result.stderr
    assert "Use --audio aac" in result.stderr
    assert not (tmp_path / "preservation").exists()
