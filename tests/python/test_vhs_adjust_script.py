"""Generated corrections: media fidelity, verification, and safe publication."""
import array
import os
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "capture/QualityChecks/vhs_quality.sh"


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), capture_output=True, timeout=30, **kwargs)


def ffmpeg(*args):
    result = run("ffmpeg", "-nostdin", "-v", "error", "-y", *args)
    assert result.returncode == 0, result.stderr.decode()
    return result.stdout


@pytest.fixture(scope="module")
def media(tmp_path_factory):
    if not all(shutil.which(t) for t in ("ffmpeg", "ffprobe", "setsid")):
        pytest.skip("ffmpeg, ffprobe and setsid are needed")
    d = tmp_path_factory.mktemp("adjust_media")
    tone = "aevalsrc=0.25*sin(2*PI*440*t)|0.5*sin(2*PI*660*t):s=48000"
    ffmpeg("-f", "lavfi", "-i", "color=size=64x48:rate=5", "-f", "lavfi", "-i", tone,
           "-t", "32", "-c:v", "ffv1", "-threads", "1", "-c:a", "pcm_s16le", d / "long.mkv")
    ffmpeg("-f", "lavfi", "-i", "color=size=720x480:rate=30000/1001", "-f", "lavfi", "-i", tone,
           "-t", "1", "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-threads", "1",
           "-c:a", "pcm_s16le", d / "short.dv")
    ffmpeg("-i", d / "long.mkv", "-t", "2", "-c:v", "mpeg2video", "-threads", "1",
           "-c:a", "mp2", d / "tape.mpg")
    return d


def generate(source, bright=False):
    # Exercise the production generator without running a full capture report.
    text = TOOL.read_text()
    function = text.split("_emit_optimal_cmd() {", 1)[1].split(
        "\n# Emits a ready-to-run ffmpeg command", 1)[0]
    command = "_emit_optimal_cmd() {" + function + '''
_emit_optimal_cmd A "$1" "$2" 128 128 75 none none "$3" 30
'''
    result = run("bash", "-c", command, "generate", source, "200" if bright else "128",
                 "30" if bright else "0")
    assert result.returncode == 0, result.stderr.decode()
    return source.with_name(source.stem + "_adjust.sh")


def execute(script, *args, sample=False, tools=None):
    env = dict(os.environ, SAMPLE="1" if sample else "0")
    if tools:
        env["PATH"] = f"{tools}:{env['PATH']}"
    return run("setsid", "bash", script, *args, env=env, stdin=subprocess.DEVNULL)


def stub(tools, name, body):
    tools.mkdir(exist_ok=True)
    path = tools / name
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(0o755)


@pytest.mark.parametrize("channel", ["left", "right"])
def test_dv_routing_keeps_selected_samples_exactly(media, tmp_path, channel):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    result = execute(script, "--yes", "--audio", channel)
    assert result.returncode == 0, result.stderr.decode()
    original = ffmpeg("-i", source, "-map", "0:a:0", "-f", "s16le", "-")
    corrected = ffmpeg("-i", tmp_path / "tape_adjusted.mkv", "-map", "0:a:0", "-f", "s16le", "-")
    samples = array.array("h", original)
    chosen = samples[0 if channel == "left" else 1::2]
    expected = array.array("h", (s for value in chosen for s in (value, value)))
    assert corrected == expected.tobytes()


def test_mpg_verification_counts_decoded_pictures(media, tmp_path):
    source = tmp_path / "tape.mpg"
    shutil.copy2(media / "tape.mpg", source)
    script = generate(source)
    tools = tmp_path / "tools"
    # Model an MPEG input with two more packets than decoded pictures.
    stub(tools, "ffprobe", '''
if [[ " $* " == *' -count_packets '* && ${!#} == *.mpg ]]; then
    echo 12
else
    exec "''' + shutil.which("ffprobe") + '''" "$@"
fi
''')
    result = execute(script, "--yes", tools=tools)
    assert result.returncode == 0, result.stderr.decode()
    assert b"Verified: 10 pictures" in result.stdout


def test_generated_paths_are_literal(media, tmp_path):
    source = tmp_path / 'capture $HOME $(touch INJECTED) `touch BACKTICK` \'single\' "quote".dv'
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    result = run("setsid", "bash", script, "--yes", cwd=tmp_path, stdin=subprocess.DEVNULL)
    assert result.returncode == 0, result.stderr.decode()
    assert source.with_name(source.stem + "_adjusted.mkv").is_file()
    assert not (tmp_path / "INJECTED").exists()
    assert not (tmp_path / "BACKTICK").exists()
    dry = execute(script, "--dry-run", "--audio", "left")
    assert dry.returncode == 0
    printed = re.search(r"(?ms)^  ffmpeg .*?\n\n", dry.stdout.decode()).group()
    args = shlex.split(printed.replace("\\\n", " "))
    assert args[args.index("-i") + 1] == str(source)
    assert args[-1] == str(source.with_name(source.stem + "_adjusted.mkv"))
    assert args[args.index("-c:a") + 1] == "flac"


@pytest.mark.parametrize("shortened", [False, True])
@pytest.mark.parametrize("window, pictures", [("-ss 30 -t 60", 10), ("-ss 1 -t 1", 5)])
def test_sample_verifies_the_decoded_window(media, tmp_path, shortened, window, pictures):
    source = tmp_path / "tape.mkv"
    shutil.copy2(media / "long.mkv", source)
    script = generate(source)
    script.write_text(script.read_text().replace('SEEK="-ss 30 -t 60"', f'SEEK="{window}"'))
    sample = tmp_path / "tape_adjusted_sample.mkv"
    sample.write_bytes(b"earlier sample")
    tools = tmp_path / "tools"
    stub(tools, "ffmpeg", '''
args=("$@")
if [[ ${args[-1]} == *.mkv ]]; then
    last=${args[-1]}; unset 'args[-1]'
    exec "''' + shutil.which("ffmpeg") + '''" "${args[@]}" -frames:v 1 "$last"
fi
exec "''' + shutil.which("ffmpeg") + '''" "$@"
''')
    result = execute(script, "--yes", sample=True, tools=tools if shortened else None)
    if shortened:
        assert result.returncode != 0
        assert sample.read_bytes() == b"earlier sample"
        assert Path(str(sample) + ".unverified").exists()
    else:
        assert result.returncode == 0, result.stderr.decode()
        assert f"Verified: {pictures} pictures".encode() in result.stdout
        assert sample.read_bytes() != b"earlier sample"


def test_empty_sample_preserves_earlier_result(media, tmp_path):
    source = tmp_path / "short.dv"
    shutil.copy2(media / "short.dv", source)
    sample = tmp_path / "short_adjusted_sample.mkv"
    sample.write_bytes(b"earlier sample")
    result = execute(generate(source), "--yes", sample=True)
    assert result.returncode != 0
    assert sample.read_bytes() == b"earlier sample"


def test_sample_preserves_pictures_with_irregular_timestamps(media, tmp_path):
    source = tmp_path / "irregular.mkv"
    ffmpeg("-i", media / "long.mkv", "-vf", r"setpts=PTS+gte(N\,155)/TB", "-vsync", "0",
           "-c:v", "ffv1", "-threads", "1", "-c:a", "copy", source)
    result = execute(generate(source), "--yes", sample=True)
    assert result.returncode == 0, result.stderr.decode()
    assert b"Verified: 10 pictures" in result.stdout


def test_sample_reference_has_no_muxer_warning_for_a_backward_timestamp_step(tmp_path):
    if not all(shutil.which(t) for t in ("ffmpeg", "ffprobe", "setsid")):
        pytest.skip("ffmpeg, ffprobe and setsid are needed")
    for name, duration, offset in (("a", 31, 0), ("b", 3, 29)):
        ffmpeg("-f", "lavfi", "-i", "color=size=64x48:rate=30", "-t", str(duration),
               "-c:v", "mpeg2video", "-bf", "0", "-g", "15", "-threads", "1",
               "-output_ts_offset", str(offset), tmp_path / (name + ".mpg"))
    source = tmp_path / "splice.mpg"
    source.write_bytes((tmp_path / "a.mpg").read_bytes() + (tmp_path / "b.mpg").read_bytes())
    script = generate(source)
    script.write_text(script.read_text().replace('SEEK="-ss 30 -t 60"', 'SEEK="-ss 0 -t 60"')
                      .replace("-preset slower", "-preset ultrafast"))
    result = execute(script, "--yes", sample=True)
    assert result.returncode == 0, result.stderr.decode()
    assert b"Verified: 1020 pictures" in result.stdout
    assert b"[null @" not in result.stderr


@pytest.mark.parametrize("knee, scale", [("200", "1"), ("0", "1.2")])
@pytest.mark.parametrize("tool", [TOOL, ROOT / "capture/QualityChecks/hi8_quality.sh"])
def test_report_commands_quote_paths(media, tmp_path, knee, scale, tool):
    source = tmp_path / 'tape \'single\' "double" $HOME.dv'
    shutil.copy2(media / "short.dv", source)
    body = tool.read_text().split("_emit_cmd() {", 1)[1].split("\n}\n", 1)[0]
    result = run("bash", "-c", "_emit_cmd() {" + body + '\n}\n_emit_cmd A "$1" "$2" "$3"',
                 "report", source, knee, scale)
    assert result.returncode == 0, result.stderr.decode()
    command = re.search(r"(?m)^  ffmpeg .+$", result.stdout.decode()).group()
    args = shlex.split(command)
    assert args[args.index("-i") + 1] == str(source)
    assert args[-1] == str(source.with_name(source.stem + "_corrected.mkv"))


def test_write_protected_output_does_not_prompt_under_yes(media, tmp_path):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    output = tmp_path / "tape_adjusted.mkv"
    output.write_bytes(b"earlier result")
    output.chmod(0o444)
    master, slave = pty.openpty()
    try:
        proc = subprocess.Popen(["bash", str(script), "--yes"], stdin=slave, stdout=slave, stderr=slave,
                                start_new_session=True)
        os.close(slave)
        said = b""
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if select.select([master], [], [], 0.1)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                said += chunk
                if b"mv: replace" in said:
                    os.write(master, b"n\n")
            if proc.poll() is not None:
                break
        proc.wait(timeout=2)
        assert proc.returncode == 0, said.decode(errors="replace")
        assert b"mv: replace" not in said
        assert output.read_bytes() != b"earlier result"
    finally:
        os.close(master)
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def test_unpublished_output_cannot_exit_successfully(media, tmp_path):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    output = tmp_path / "tape_adjusted.mkv"
    output.write_bytes(b"earlier result")
    tools = tmp_path / "tools"
    stub(tools, "mv", '''
[[ ${!#} != *tape_adjusted.mkv ]] || exit 0
exec "''' + shutil.which("mv") + '''" "$@"
''')
    result = execute(script, "--yes", tools=tools)
    assert result.returncode != 0
    assert output.read_bytes() == b"earlier result"
    assert Path(str(output) + ".unverified").is_file()


def test_yes_cannot_bypass_the_level_two_warning(media, tmp_path):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    result = execute(generate(source, bright=True), "--yes")
    assert result.returncode != 0
    assert b"Type 'yes' to proceed anyway" in result.stdout
    assert not (tmp_path / "tape_adjusted.mkv").exists()


@pytest.mark.parametrize("command", ["ffmpeg", "ffprobe"])
@pytest.mark.parametrize("requested_signal", [signal.SIGTERM, signal.SIGINT])
def test_signal_stops_the_running_child(media, tmp_path, command, requested_signal):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    output = tmp_path / "tape_adjusted.mkv"
    output.write_bytes(b"earlier result")
    marker = tmp_path / "running"
    stopped = tmp_path / "stopped"
    tools = tmp_path / "tools"
    tools.mkdir()
    child = tools / command
    child.write_text('''#!/usr/bin/env python3
import os, signal, sys, time
from pathlib import Path
marker, stopped = Path(''' + repr(str(marker)) + '''), Path(''' + repr(str(stopped)) + ''')
def end(signum, frame):
    stopped.touch()
    sys.exit(143)
signal.signal(signal.SIGTERM, end)
if ''' + repr(command) + ''' == "ffmpeg":
    Path(sys.argv[-1]).write_bytes(b"partial encode")
marker.write_text(str(os.getpid()))
time.sleep(30)
''')
    child.chmod(0o755)
    proc = subprocess.Popen(["bash", str(script), "--yes"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}"), start_new_session=True)
    try:
        deadline = time.monotonic() + 10
        while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        assert marker.exists(), "the child did not start"
        proc.send_signal(requested_signal)
        out, err = proc.communicate(timeout=3)
        assert proc.returncode == 128 + requested_signal, out + err
        assert stopped.exists(), "TERM did not reach the running child"
        assert not Path("/proc", marker.read_text()).exists(), "the child was not reaped"
        assert output.read_bytes() == b"earlier result"
        assert Path(str(output) + ".unverified").is_file()
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()


def test_interrupt_reaches_the_real_encoder(media, tmp_path):
    source = tmp_path / "tape.mkv"
    shutil.copy2(media / "long.mkv", source)
    script = generate(source)
    output = tmp_path / "tape_adjusted.mkv"
    output.write_bytes(b"earlier result")
    tools = tmp_path / "tools"
    stub(tools, "ffmpeg", 'exec "' + shutil.which("ffmpeg") + '" -re "$@"\n')
    proc = subprocess.Popen(["bash", str(script), "--yes"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}"), start_new_session=True)
    try:
        deadline = time.monotonic() + 10
        while not list(tmp_path.glob("*.in-progress.*/tape_adjusted.mkv")) and proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        assert list(tmp_path.glob("*.in-progress.*/tape_adjusted.mkv")), "the encoder did not open its output"
        proc.send_signal(signal.SIGINT)
        out, err = proc.communicate(timeout=3)
        assert proc.returncode == 130, out + err
        assert output.read_bytes() == b"earlier result"
        assert Path(str(output) + ".unverified").exists()
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()


def test_interrupt_between_launch_and_pid_registration(media, tmp_path):
    source = tmp_path / "tape.dv"
    shutil.copy2(media / "short.dv", source)
    script = generate(source)
    output = tmp_path / "tape_adjusted.mkv"
    output.write_bytes(b"earlier result")
    tools = tmp_path / "tools"
    stub(tools, "ffmpeg", 'exec sleep 30\n')
    pid_file = tmp_path / "child_pid"
    command = '''
set -T
_race_sent=0
trap 'if [[ "$BASH_COMMAND" == "ADJUSTMENT_PID=\\$!" && $_race_sent == 0 ]]; then
    _race_sent=1
    printf "%s" "$!" > "$RACE_PID_FILE"
    kill -INT "$BASHPID"
fi' DEBUG
source "$1" --yes
'''
    proc = subprocess.Popen(["bash", "-c", command, "race", str(script)], start_new_session=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", RACE_PID_FILE=str(pid_file)))
    try:
        out, err = proc.communicate(timeout=3)
        assert proc.returncode == 130, out + err
        assert pid_file.exists(), "the launch window was not exercised"
        assert not Path("/proc", pid_file.read_text()).exists()
        assert output.read_bytes() == b"earlier result"
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
