"""No tool writes DV through FFmpeg's DV muxer.

Given audio as well as a picture, the muxer drops a picture whenever the audio
runs short, and ffmpeg still exits 0. A camcorder's audio always runs a little
short, so every `-c copy` into a .dv lost a frame every twelve minutes or so.
Even without audio it rewrites the VAUX and subcode blocks. DV is therefore cut
by byte copy, and taken out of an AVI with `-f data`.

This reads the commands, so it sees `-f dv` as an output and an output path
ending in .dv. It cannot see an output path held in a variable, which is how the
two quality tools reached the muxer: they are pinned by name below, and by the
functional test that runs what they generate."""
import importlib.util
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
POLICY_SPEC = importlib.util.spec_from_file_location("input_policy", ROOT / "tests/watch_file_access.py")
POLICY = importlib.util.module_from_spec(POLICY_SPEC)
POLICY_SPEC.loader.exec_module(POLICY)

PY_OUTPUT_FORMAT = re.compile(r"""["']-f["'],\s*["']dv["'](?!\s*,\s*["']-i["'])""")
PY_OUTPUT_PATH = re.compile(r"""\[\s*["']ffmpeg["'][^\]]*\.dv["']\s*\]""")
SHELL_FFMPEG = re.compile(r"(^|[\s;|&(])ffmpeg(\s|$)")


def logical_lines(text):
    """(line number, text) with backslash continuations joined."""
    held, first = "", 0
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        first = first or number
        if line.endswith("\\"):
            held += line[:-1] + " "
            continue
        yield first, held + line
        held, first = "", 0


def shell_outputs(text):
    found = []
    for number, line in logical_lines(text):
        if line.startswith("#") or re.match(r"(echo|printf)\b", line) or not SHELL_FFMPEG.search(line):
            continue
        # The command proper: what follows is a pipe or a redirection.
        command = re.split(r"\s(?:\||\d?>&?\d?\S*)", line)[0]
        tokens = command.split()
        formats = [tokens[i + 1:i + 3] for i, t in enumerate(tokens) if t == "-f"]
        if any(f[:1] == ["dv"] and f[1:] != ["-i"] for f in formats):
            found.append((number, line))
        elif tokens and tokens[-1].strip("\"'").endswith(".dv") and not any(f[:1] == ["data"] for f in formats):
            found.append((number, line))
    return found


def python_outputs(text):
    return [m.group(0) for pattern in (PY_OUTPUT_FORMAT, PY_OUTPUT_PATH) for m in pattern.finditer(text)]


@pytest.mark.parametrize("command", [
    'ffmpeg -i in.dv -c copy -f dv out.dv',
    'ffmpeg -i "$INPUT" -c copy "$WORK/preview.dv"',
    'exec ffmpeg -i a -c:a copy -c:v dvvideo b.dv',
    'ffmpeg -y -ss "$S" \\\n    -i "$IN" -t "$D" \\\n    -c copy "${WORK_DIR}/repaired_preview.dv"',
    'stdbuf -eL ffmpeg -hide_banner -stats \\\n    -i "$INPUT" -c copy -f dv \\\n    "$OUT" 2>&1 | gawk \'',
    'if ffmpeg -i "$infile" -map 0:v -c copy -f dv "$outfile"; then',
])
def test_the_scan_finds_a_shell_command_writing_through_the_muxer(command):
    assert shell_outputs(command)


@pytest.mark.parametrize("command", [
    'ffmpeg -f dv -i in.dv -c copy out.mkv',
    'ffmpeg -nostdin -y -f dv -i "$SOURCE" -c copy "$TMP"',
    'ffmpeg -i in.avi -map 0:v:0 -c:v copy -an -f data out.dv',
    'ffmpeg -i in.dv -an -f framemd5 region.framemd5',
    '# ffmpeg -i a -c copy b.dv',
    'echo "  ffmpeg -i a -c copy b.dv"',
    'printf "ffmpeg -i %s -c copy out.dv\\n"',
    'cp in.dv out.dv',
    'ffprobe -v error in.dv',
])
def test_the_scan_leaves_other_commands_alone(command):
    assert not shell_outputs(command)


@pytest.mark.parametrize("source", [
    '["ffmpeg", "-i", src, "-c", "copy", "-f", "dv", out]',
    '["ffmpeg", "-i", src, "-c", "copy", "out.dv"]',
    '["ffmpeg", "-i", src,\n "-c", "copy",\n "-f", "dv", out]',
])
def test_the_scan_finds_a_python_command_writing_through_the_muxer(source):
    assert python_outputs(source)


@pytest.mark.parametrize("source", [
    '["ffmpeg", "-f", "dv", "-i", "pipe:0", "-pix_fmt", "yuv411p", "-f", "rawvideo", "-"]',
    '["ffmpeg", "-i", src, "-map", "0:v:0", "-c:v", "copy", "-an", "-f", "data", "-"]',
])
def test_the_scan_leaves_other_python_alone(source):
    assert not python_outputs(source)


def tracked_scripts():
    """Every published .sh and .py file outside tests/. The tree is walked, so
    the pass record holds each folder's listing and a new script reruns this
    test; git leaves out what it ignores."""
    listed = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--cached", "--others",
                             "--exclude-standard"], capture_output=True, text=True)
    if listed.returncode != 0:
        pytest.skip("git is needed to list the published scripts")
    published = set(listed.stdout.split("\0"))
    found = []
    for here, subdirs, files in POLICY.repository_walk(str(ROOT)):
        rel = Path(here).relative_to(ROOT)
        if rel == Path("."):
            subdirs[:] = [name for name in subdirs if name != "tests"]
        found += [ROOT / rel / name for name in files
                  if name.endswith((".sh", ".py")) and (rel / name).as_posix() in published]
    return sorted(found)


def test_no_tracked_script_writes_through_the_dv_muxer():
    found = []
    for path in tracked_scripts():
        text = path.read_text(encoding="utf-8", errors="replace")
        hits = python_outputs(text) if path.suffix == ".py" else shell_outputs(text)
        found += [f"{path.relative_to(ROOT)}: {hit}" for hit in hits]
    assert not found


@pytest.mark.parametrize("tool", ["capture/QualityChecks/vhs_quality.sh", "capture/QualityChecks/hi8_quality.sh"])
def test_the_quality_tools_keep_dv_corrections_out_of_a_dv_or_avi_file(tool):
    # Their output name is built in a variable, where the scan above cannot see
    # it. A kept extension is what sent these through the muxer.
    text = (ROOT / tool).read_text(encoding="utf-8")
    assert 'container_ext="$ext"' not in text
    assert 'video_codec="-c:v dvvideo"\n        container_ext="mkv"' in text
