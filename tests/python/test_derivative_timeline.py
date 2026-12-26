"""Where a file made from a source shows its source's pictures.

Small files made with ffmpeg; no media or archive access."""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/derivative_timeline.py'
spec = importlib.util.spec_from_file_location('derivative_timeline', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

FIELD = 1001 / 60000


def test_shared_cache_survives_sessions_and_invalidates_changed_media(tmp_path, monkeypatch):
    source, made = tmp_path / "source", tmp_path / "copy"
    source.write_bytes(b"source")
    made.write_bytes(b"copy")
    cache = tmp_path / "cache"
    monkeypatch.setenv("XDG_CACHE_HOME", str(cache))
    calls = []

    def measure(src, der):
        calls.append((src, der))
        return {"file": der, "source": src, "stamp": m.stamp(der), "source_stamp": m.stamp(src),
                "shift": 0.07, "rate": 1.0, "measured_by": f"derivative_timeline.py {m.__version__}"}

    monkeypatch.setattr(m, "measure", measure)
    first = m.cached_measure(str(source), str(made))
    assert m.cached_measure(str(source), str(made)) == first
    assert len(calls) == 1
    for path in (source, made):
        path.write_bytes(path.read_bytes() + b"changed")
        m.cached_measure(str(source), str(made))
    assert len(calls) == 3
    record = next(cache.rglob("*.json"))
    record.write_text("truncated")
    m.cached_measure(str(source), str(made))
    assert len(calls) == 4
    assert len(list(cache.rglob("*.json"))) == 1
    assert not list(cache.rglob(".timeline-*"))
    # An unavailable cache remains a performance issue, not a playback error.
    unavailable = tmp_path / "cache-is-a-file"
    unavailable.write_text("x")
    monkeypatch.setenv("XDG_CACHE_HOME", str(unavailable))
    assert m.cached_measure(str(source), str(made))["shift"] == 0.07


def touch(path, size=10):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b'x' * size)
    return path


def cli(*args):
    return subprocess.run(['python3', str(TOOL), *map(str, args)], text=True, capture_output=True)


def test_the_source_is_one_the_run_lists_named_as_the_ai_runs_name_it(tmp_path):
    dvds = tmp_path / 'DVDs'
    mpg = touch(dvds / '20030402 SCHOOL CONCERT HQ_trimmed.mpg')
    other = touch(dvds / '19950716&19950903_trimmed.mpg')
    run = dvds / 'enhanced' / 'ai' / '20030402_SCHOOL_CONCERT_HQ_trimmed_20261020-175743'
    (run / 'videos').mkdir(parents=True)
    (run / 'run.json').write_text(json.dumps({'sources': [str(other), str(mpg)]}))
    made = touch(run / 'videos' / '20030402_SCHOOL_CONCERT_HQ_trimmed_mask8_20261020_175743_hi8dv_x2_x2plus.mp4')
    assert m.source_of(str(made)) == str(mpg)
    batch = touch(dvds / 'enhanced' / 'non-ai' / 'batch' / 'videos' / '19950716&19950903_trimmed_balanced_60fps.mp4')
    (batch.parent.parent / 'run.json').write_text(json.dumps({'sources': [str(mpg), str(other)]}))
    assert m.source_of(str(batch)) == str(other)
    result = cli('source', made)
    assert result.returncode == 0 and result.stdout == f'{mpg}\n'


def test_the_source_one_folder_up_is_the_longest_name_extended(tmp_path):
    capture = tmp_path / 'captures'
    plain = touch(capture / 'hi8_19980503-19990429.dv')
    trim = touch(capture / 'hi8_19980503-19990429_new_trim.dv')
    touch(capture / 'hi8_19980503-19990429_new_trim.annotations' / 'alignment.json')
    made = touch(capture / 'enhanced_non_ai' / 'hi8_19980503-19990429_new_trim_hi8dv_60fps_crf23.mp4')
    assert m.source_of(str(made)) == str(trim)
    older = touch(capture / 'enhanced' / 'hi8_19980503-19990429_mask8_20260712_hi8dv_x2.mp4')
    assert m.source_of(str(older)) == str(plain)
    # A file beside its namesake is not made from it: a trim, a repair.
    assert m.source_of(str(trim)) is None
    unrelated = touch(capture / 'enhanced' / 'hi8_19990429-20001215_mask8.mp4')
    assert m.source_of(str(unrelated)) is None
    assert cli('source', unrelated).returncode == 1


def test_a_copy_two_folders_up_follows_the_repair_of_the_capture_it_was_made_from(tmp_path):
    capture = tmp_path / 'captures'
    ai = capture / 'enhanced' / 'ai'
    repaired = touch(capture / 'hi8_19950622-19950715_repaired.dv')
    made = touch(ai / 'hi8_19950622-19950715_mask8_20260701_112156_hi8dv_x2_x2plus.mp4')
    assert m.source_of(str(made)) == str(repaired)
    assert cli('source', made).stdout == f'{repaired}\n'
    # Another capture of the same tape is a shorter name extended, so the
    # repair of the session the copy names wins.
    march = touch(capture / 'hi8_19940521-19950523_HolidayWeekend.dv')
    may = touch(capture / 'hi8_19940521-19950523_HolidayWeekend_20260522_1017_repaired.dv')
    made = touch(ai / 'hi8_19940521-19950523_HolidayWeekend_20260522_1017_mask8_20260629_hi8dv_x2.mp4')
    assert m.source_of(str(made)) == str(may)
    assert m.source_of(str(touch(ai / 'hi8_19940521-19950523_HolidayWeekend_mask8_x2.mp4'))) == str(march)
    # While the capture itself is there, it is the source, not its repair.
    plain = touch(capture / 'hi8_19950622-19950715.dv')
    assert m.source_of(str(ai / 'hi8_19950622-19950715_mask8_20260701_112156_hi8dv_x2_x2plus.mp4')) == str(plain)
    # A copy of a trim no longer kept has none: the new trim's repair is not it.
    touch(capture / 'hi8_19980503-19990429_new_trim_repaired.dv')
    assert m.source_of(str(touch(ai / 'hi8_19980503-19990429_mask8_20260712_hi8dv_x2.mp4'))) is None
    # A copy of the repaired file is named for it, and follows it.
    july = touch(capture / 'hi8_20020712-20020824_repaired.dv')
    made = touch(capture / 'enhanced' / 'non-ai' / 'hi8_20020712-20020824_repaired_hi8dv_60fps_crf23.mp4')
    assert m.source_of(str(made)) == str(july)


def ffmpeg(*args):
    subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-y', *map(str, args)], check=True)


def first_picture(path):
    """The first picture's time from the container start, as mpv shows it."""
    def probe(*args):
        return subprocess.run(['ffprobe', '-v', 'error', *args, '-of', 'default=nw=1:nk=1', str(path)],
                              capture_output=True, text=True, check=True).stdout.split()
    start = float(probe('-show_entries', 'format=start_time')[0])
    times = probe('-select_streams', 'v:0', '-read_intervals', '%+#3', '-show_entries',
                  'frame=best_effort_timestamp_time')
    return min(float(t) for t in times) - start


@pytest.fixture(scope='module')
def media(tmp_path_factory):
    """A DVD-like transfer whose picture starts three pictures after its
    audio, and encodes of it: from its first picture at a picture a field,
    and at a picture a frame; two fields late; missing a picture."""
    if not shutil.which('ffmpeg') or not shutil.which('ffprobe'):
        pytest.skip('ffmpeg and ffprobe make the files')
    pytest.importorskip('numpy')
    d = tmp_path_factory.mktemp('derivative')
    ffmpeg('-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=12.2',
           '-f', 'lavfi', '-i', 'testsrc2=size=160x120:rate=30000/1001:duration=12',
           '-map', '1:v', '-map', '0:a', '-vf', 'setpts=PTS+3', '-c:v', 'mpeg2video', '-q:v', '2',
           '-c:a', 'mp2', '-f', 'vob', d / 'tape_trimmed.mpg')
    fields = 'setpts=PTS-STARTPTS,bwdif=mode=send_field:deint=all'
    for name, vf in (('fields', fields), ('frames', 'setpts=PTS-STARTPTS'),
                     ('late', fields + ',tpad=start=2:start_mode=clone'),
                     ('dropped', fields + r",select='not(eq(n\,500))',setpts=N/(60000/1001)/TB")):
        ffmpeg('-i', d / 'tape_trimmed.mpg', '-an', '-vf', vf, '-c:v', 'libx264', '-preset', 'ultrafast',
               '-crf', '12', d / f'tape_trimmed_{name}.mp4')
    ffmpeg('-f', 'lavfi', '-i', 'mandelbrot=size=160x120:rate=60000/1001', '-t', '12', '-c:v', 'libx264',
           '-preset', 'ultrafast', d / 'tape_trimmed_unrelated.mp4')
    return d


def test_an_encode_from_the_first_picture_is_shifted_by_the_picture_s_late_start(media):
    source = media / 'tape_trimmed.mpg'
    lead = first_picture(source)
    assert 0.1 < lead < 0.12                                     # the audio starts three pictures first
    for name in ('fields', 'frames'):
        t = m.measure(str(source), str(media / f'tape_trimmed_{name}.mp4'))
        assert abs(t['shift'] - lead) < 0.001 and abs(t['rate'] - 1) < 1e-5, (name, t)
        assert t['source_size'] == source.stat().st_size and len(t['places']) == 3


def test_an_encode_two_fields_late_is_measured_so(media):
    t = m.measure(str(media / 'tape_trimmed.mpg'), str(media / 'tape_trimmed_late.mp4'))
    assert abs(t['shift'] - (first_picture(media / 'tape_trimmed.mpg') - 2 * FIELD)) < 0.001
    assert m.describe(t) == f"tape_trimmed_late.mp4 is tape_trimmed.mpg from {t['shift']:+.6f} s"


def test_a_missing_picture_or_another_recording_is_refused(media):
    with pytest.raises(ValueError, match='one straight line'):
        m.measure(str(media / 'tape_trimmed.mpg'), str(media / 'tape_trimmed_dropped.mp4'))
    result = cli('measure', media / 'tape_trimmed_unrelated.mp4', media / 'tape_trimmed.mpg')
    assert result.returncode == 1 and 'matched tape_trimmed.mpg at 0 of 7 places' in result.stderr


def test_a_measurement_holds_while_neither_file_changes(media, tmp_path):
    source, made = media / 'tape_trimmed.mpg', tmp_path / 'tape_trimmed_fields.mp4'
    shutil.copy2(media / made.name, made)
    t = m.measure(str(source), str(made))
    assert m.current(t, str(made), str(source))
    assert not m.current(t, str(made), str(media / 'tape_trimmed_frames.mp4'))
    # Rewritten at the same size, its modification time put back as a copy
    # keeps it: another file all the same.
    st = made.stat()
    made.write_bytes((media / 'tape_trimmed_late.mp4').read_bytes()[:st.st_size].ljust(st.st_size, b'\0'))
    os.utime(made, ns=(st.st_atime_ns, st.st_mtime_ns))
    assert made.stat().st_size == st.st_size and not m.current(t, str(made), str(source))


def test_without_numpy_or_ffmpeg_nothing_is_measured(media, monkeypatch):
    monkeypatch.setitem(sys.modules, 'numpy', None)                       # import numpy raises ImportError
    with pytest.raises(ValueError, match=r'NumPy \(python3-numpy\) is not installed'):
        m.measure(str(media / 'tape_trimmed.mpg'), str(media / 'tape_trimmed_fields.mp4'))
    monkeypatch.setattr(m.shutil, 'which', lambda name: None if name == 'ffprobe' else f'/usr/bin/{name}')
    with pytest.raises(ValueError, match='ffprobe not found'):
        m.measure(str(media / 'tape_trimmed.mpg'), str(media / 'tape_trimmed_fields.mp4'))
