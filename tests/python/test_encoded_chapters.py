"""The shared chapter helper must distinguish absent audio from a failed probe."""
import os
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize("probe_exit, probe_output, origin, sync_exit, expected, verified, saved_metadata", [
    (1, "", "0.000000", 0, 2, False, False),
    (1, "1\n", "0.000000", 0, 2, False, False),
    (0, "", None, 0, 0, False, False),
    (0, "1\n", "0.000000", 0, 0, True, False),
    (0, "1\n", "-0.033367", 0, 0, True, False),
    (0, "1\n", None, 0, 2, False, False),
    (0, "1\n", "0..1", 0, 2, False, False),
    (0, "1\n", "0.000000", 1, 2, True, False),
    (0, "1\n", "0.500000", 0, 0, True, True),
])
def test_chaptered_audio_verification(tmp_path, probe_exit, probe_output, origin, sync_exit, expected, verified, saved_metadata):
    tools = tmp_path / "tools"
    tools.mkdir()
    for name, body in {
        "ffprobe": 'printf "%s" "$PROBE_OUTPUT"\nexit "$PROBE_EXIT"\n',
        "chapters": 'printf "CHAPTERS_APPLIED\\n"\n',
    }.items():
        path = tools / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o755)
    (tmp_path / "av_sync_check.py").write_text(
        'import sys\nprint("AUDIO_VERIFIED", sys.argv[1:])\nsys.exit(' + str(sync_exit) + ')\n')
    chapters = tmp_path / "chapters.txt"
    chapters.write_text("CHAPTER01=00:00:00.000\nCHAPTER01NAME=Opening\n")
    transcript = tmp_path / "transcript"
    transcript.write_text(f"   Chapters: {chapters}\n" + (
        f"  A/V start:  video {origin}s (first presented frame)\n" if origin is not None else ""))
    if saved_metadata:
        transcript.unlink()
    # Batch callers test the helper's status, so errexit is suppressed inside
    # it. Exercise that context, rather than letting set -e catch the failure.
    result = subprocess.run([
        "bash", "-c", '''
set -euo pipefail
source "$1/lib/encoded_chapters.sh"
ENCODED_CHAPTERS_LIB_DIR=$2
ENCODED_CHAPTERS_TOOL=$2/tools/chapters
if embed_encoded_chapters "$2/transcript" "$2/output.mp4" "$2/source.dv" encoded "$SAVED_CHAPTERS" "$SAVED_ORIGIN" "$SAVED_GENPTS"; then
    exit 0
else
    exit $?
fi
''', "test", str(ROOT), str(tmp_path),
    ], env=dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}",
                PROBE_EXIT=str(probe_exit), PROBE_OUTPUT=probe_output,
                SAVED_CHAPTERS=str(chapters) if saved_metadata else "",
                SAVED_ORIGIN=str(origin) if saved_metadata else "", SAVED_GENPTS="true" if saved_metadata else ""),
        capture_output=True, text=True, timeout=10)
    assert result.returncode == expected, result.stdout + result.stderr
    assert "CHAPTERS_APPLIED" in result.stdout
    assert ("AUDIO_VERIFIED" in result.stdout) == verified
    if probe_exit:
        assert "could not probe the chaptered output's audio" in result.stderr
    if verified:
        assert str(origin) in result.stdout
        if saved_metadata:
            assert "--genpts" in result.stdout
    elif not probe_exit and probe_output:
        assert "did not report the video origin" in result.stderr


@pytest.mark.parametrize("moved", [False, True])
def test_failed_quarantine_rename_keeps_recovery_state(tmp_path, moved):
    text = (ROOT / "video_processing/batch_enhance_video.sh").read_text()
    functions = "\n".join(name + "() {" + text.split(name + "() {", 1)[1].split("\n}\n", 1)[0] + "\n}"
                          for name in ("kept_output", "add_output_chapters"))
    output = tmp_path / "tape.mp4"
    output.write_bytes(b"unchecked encode")
    result = subprocess.run(["bash", "-c", 'source "$2/lib/run_lib.sh"\n' + functions + '''
RUN_DIR=$1 SOURCE=$1/tape.dv SOURCE_ABS=$SOURCE AUDIO_MODE=aac
OUTPUT_FILE=$1/tape.mp4 ENCODED_STATE=$1/encoded TRANSCRIPT=$1/transcript RECOVERY_STATE=$1/recovery.json
embed_encoded_chapters() { return 2; }
run_rename_video() {
    [[ $2 == "$OUTPUT_FILE" && $3 == "$OUTPUT_FILE.unverified" ]] || exit 99
    [[ $MOVE_FILE != yes ]] || mv -- "$2" "$3"
    return 1
}
add_output_chapters
status=$?
printf 'RECOVERY=%s\n' "$(kept_output)"
exit "$status"
''', "test", str(tmp_path), str(ROOT)], env=dict(os.environ, MOVE_FILE="yes" if moved else "no"),
        capture_output=True, text=True, timeout=10)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "[ERROR]" in result.stdout
    if moved:
        kept = Path(str(output) + ".unverified")
        assert kept.read_bytes() == b"unchecked encode"
        assert f"RECOVERY={kept}\n" in result.stdout
        assert not (tmp_path / "encoded").exists()
    else:
        assert output.read_bytes() == b"unchecked encode"
        assert "RECOVERY=\n" in result.stdout
        assert (tmp_path / "encoded").read_text().strip() == str(output)
        transcript = tmp_path / "transcript"
        if transcript.exists():
            assert "[PRESERVED]" not in transcript.read_text()
