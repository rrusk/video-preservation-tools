"""audit_dv_frames.py: breaks in the frame counter of a DV file's video blocks.
Synthetic raw DV frames; no media or archive access."""
import importlib.util
import json
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'dv/audit_dv_frames.py'
spec = importlib.util.spec_from_file_location('audit_dv_frames', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def frame(counter, pal=False):
    """One raw DV frame whose first video block carries `counter`."""
    size = 144000 if pal else 120000
    buf = bytearray(size)
    buf[0:4] = bytes([0x1F, 0x07, 0x00, 0xBF if pal else 0x3F])
    buf[m.COUNTER_AT] = 0x90 | counter          # section type in the high bits
    return bytes(buf)


def write(tmp_path, counters, pal=False):
    path = tmp_path / 'capture.dv'
    path.write_bytes(b''.join(frame(c, pal) for c in counters))
    return str(path)


def run(*args):
    return subprocess.run(["python3", str(TOOL), *map(str, args)], capture_output=True, text=True)


def counting(n, start=0):
    return [(start + i) % 12 for i in range(n)]


def test_consecutive_frames_pass_through_the_wrap_at_twelve(tmp_path):
    r = m.audit(write(tmp_path, counting(30, start=7)))
    assert r["counter"] and r["frames"] == 30 and r["breaks"] == []


def test_a_dropped_frame_breaks_the_counter_at_the_frame_after_it(tmp_path):
    counters = counting(40)
    del counters[25]
    r = m.audit(write(tmp_path, counters))
    assert [(b["frame"], b["step"]) for b in r["breaks"]] == [(25, 2)]
    assert r["breaks"][0]["time"] == "0:00:00.834"


def test_a_repeated_frame_is_a_step_of_nothing(tmp_path):
    counters = counting(40)
    counters.insert(10, counters[9])
    r = m.audit(write(tmp_path, counters))
    assert [(b["frame"], b["step"]) for b in r["breaks"]] == [(10, 0)]
    assert "repeat" in m.report(r)


def test_several_frames_gone_at_once_show_as_one_larger_step(tmp_path):
    counters = counting(40)
    del counters[20:26]
    r = m.audit(write(tmp_path, counters))
    assert [(b["frame"], b["step"]) for b in r["breaks"]] == [(20, 7)]
    assert "6 frames skipped" in m.report(r)


def test_a_gap_of_a_whole_cycle_does_not_show(tmp_path):
    # The stated limit: twelve frames gone leaves the count where it was.
    counters = counting(40)
    del counters[20:32]
    assert m.audit(write(tmp_path, counters))["breaks"] == []


def test_times_follow_the_frame_rate_of_the_file(tmp_path):
    counters = counting(30)
    del counters[25]
    r = m.audit(write(tmp_path, counters, pal=True))
    assert r["breaks"][0]["time"] == "0:00:01.000"


def test_dv_with_no_counter_is_not_checked_rather_than_clean(tmp_path):
    # No frame holds a count at all.
    path = write(tmp_path, [15] * 30)
    r = m.audit(path)
    assert r["counter"] is False and r["breaks"] == []
    assert r["unreadable"] == list(range(30))
    assert "not checked" in m.report(r)
    assert run(path).returncode == 1


def test_a_counter_with_breaks_is_still_a_counter(tmp_path):
    counters = counting(200)
    for at in (150, 100, 50):
        del counters[at]
    r = m.audit(write(tmp_path, counters))
    assert r["counter"] and len(r["breaks"]) == 3


@pytest.mark.parametrize("value", [3, 15])
def test_one_frame_cannot_show_a_counter(tmp_path, value):
    # A step needs two frames, so one frame proves nothing, whatever it holds.
    path = write(tmp_path, [value])
    r = m.audit(path)
    assert r["counter"] is False and r["breaks"] == []
    assert "not checked" in m.report(r)
    assert run(path).returncode == 1


def test_an_unconfirmed_counter_keeps_the_break_it_saw(tmp_path):
    # Too short to confirm a counter, but what was read is still reported.
    path = write(tmp_path, [0, 1, 3, 4])
    r = m.audit(path)
    assert [(b["frame"], b["step"]) for b in r["breaks"]] == [(2, 2)]
    assert r["counter"] is False and (r["consecutive"], r["steps"]) == (2, 3)
    text = m.report(r)
    assert "not checked" in text and "2 of 3" in text and "frame       2" in text
    assert run(path).returncode == 1
    assert json.loads(run("--json", path).stdout)["breaks"][0]["frame"] == 2


def test_a_long_unconfirmed_listing_is_shortened_in_the_text_only(tmp_path):
    # What FFmpeg's dvvideo encoder wrote when tried: 6 in every frame, a value
    # a real count could hold, so only the steps show there is no counter.
    path = write(tmp_path, [6] * 60)
    r = m.audit(path)
    assert r["counter"] is False and len(r["breaks"]) == 59
    text = m.report(r)
    assert text.count("step 0") == m.SHOWN and f"{59 - m.SHOWN} more" in text
    assert len(json.loads(run("--json", path).stdout)["breaks"]) == 59


def test_a_value_that_is_not_a_count_is_named_and_is_not_a_break(tmp_path):
    counters = counting(40)
    counters[10] = 14
    path = write(tmp_path, counters)
    r = m.audit(path)
    assert r["counter"] and r["breaks"] == [] and r["unreadable"] == [10]
    assert "no readable count" in m.report(r)
    assert run(path).returncode == 1


def test_a_gap_beside_an_unreadable_frame_still_shows(tmp_path):
    counters = counting(40)
    counters[10] = 14
    del counters[11:13]
    r = m.audit(write(tmp_path, counters))
    assert [(b["frame"], b["step"]) for b in r["breaks"]] == [(11, 3)]


def test_two_chance_steps_among_unreadable_frames_are_not_a_counter(tmp_path):
    counters = [15] * 100
    counters[50:52] = [3, 4]
    assert m.audit(write(tmp_path, counters))["counter"] is False


def test_the_exit_status_says_whether_every_file_is_consecutive(tmp_path):
    clean = tmp_path / 'clean'
    clean.mkdir()
    broken = tmp_path / 'broken'
    broken.mkdir()
    counters = counting(40)
    del counters[25]
    good, bad = write(clean, counting(40)), write(broken, counters)
    assert run(good).returncode == 0
    assert run(bad).returncode == 1
    assert run(good, bad).returncode == 1


def test_json_names_each_break(tmp_path):
    counters = counting(40)
    del counters[25]
    out = run("--json", write(tmp_path, counters))
    row = json.loads(out.stdout)
    assert row["breaks"] == [{"frame": 25, "time": "0:00:00.834", "step": 2}]


def test_a_truncated_file_is_a_failure_not_a_pass(tmp_path):
    path = tmp_path / 'capture.dv'
    path.write_bytes(b''.join(frame(c) for c in counting(5)) + b'\0' * 100)
    out = run(path)
    assert out.returncode == 1 and "truncated" in out.stdout


@pytest.mark.parametrize("argv, status, message", [
    (["--nope"], 2, "unknown option"),
    ([], 2, "Usage"),
])
def test_usage_errors(argv, status, message):
    out = run(*argv)
    assert out.returncode == status and message in out.stderr
