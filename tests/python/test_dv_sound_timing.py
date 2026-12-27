"""dv_sound_timing.py: DV sound timed from the frames that hold it, through
real encodes, and the check of every picture. Synthetic DV; no archive access."""
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'lib'))
import audio_sync  # noqa: E402
import av_sync_check  # noqa: E402
import dv_sound_timing as m  # noqa: E402

TOOL = ROOT / 'lib/dv_sound_timing.py'
FRAME = 1001 / 30000
PULSES = range(15, 300, 30)                 # frames whose sound starts with a click


@pytest.fixture(autouse=True)
def scratch_root(tmp_path, monkeypatch):
    """The encoders write their run folders here, never under the user's own."""
    monkeypatch.setenv('VIDEO_PRESERVATION_ROOT', str(tmp_path / 'preservation'))


def ffmpeg(*args):
    subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-y', *map(str, args)], check=True)


def tool(*args):
    return subprocess.run([sys.executable, str(TOOL), *map(str, args)], capture_output=True, text=True)


def set_counts(path, counts, sequences=range(10)):
    """Say in the audio source packs of each frame how many samples it holds."""
    data = bytearray(path.read_bytes())
    for frame, count in enumerate(counts):
        for sequence in sequences:
            pack = frame * 120000 + sequence * 12000 + (483 if sequence % 2 else 4323)
            assert data[pack] == 0x50
            data[pack + 1] = data[pack + 1] & 0xC0 | count - 1580
    path.write_bytes(data)


@pytest.fixture(scope='module')
def two_clocks(tmp_path_factory):
    """Two recordings joined: 150 frames short of samples, then 150 with too many."""
    d = tmp_path_factory.mktemp('two_clocks')
    clicks = '+'.join(f'between(n,{round(f * 1601.6) + 200},{round(f * 1601.6) + 204})' for f in PULSES)
    path = d / 'joined.dv'
    ffmpeg('-f', 'lavfi', '-i', 'testsrc2=size=720x480:rate=30000/1001', '-f', 'lavfi',
           '-i', f"aevalsrc='0.9*({clicks})|0.9*({clicks})':s=48000", '-t', f'{300 * FRAME:.6f}',
           '-c:v', 'dvvideo', '-pix_fmt', 'yuv411p', '-c:a', 'pcm_s16le', '-f', 'dv', path)
    data = path.read_bytes()
    assert len(data) == 300 * 120000
    set_counts(path, [1585] * 150 + [1618] * 150)
    return path


def heard_clicks(path):
    """Seconds from each click's own DV frame to where the copy plays it."""
    window = audio_sync.decode_window(path, 0, 12)
    found = []
    for frame in PULSES:
        centre = frame * FRAME
        times = window.times(np.arange(len(window.audio)))
        near = np.flatnonzero(np.abs(times - centre) < 0.2)
        found.append(times[near[np.argmax(np.abs(window.audio[near]))]] - centre)
    return np.array(found)


def counts_that_drift(per_frame, frames):
    """Whole sample counts whose running total follows `per_frame`."""
    return np.diff(np.floor(np.arange(frames + 1) * per_frame)).astype(int)


def test_a_steady_clock_needs_one_line():
    assert m.knots(counts_that_drift(1601.53, 20000), 60) == [0, 20000]


def test_every_frame_stays_within_the_spread_across_joined_clocks():
    counts = np.r_[counts_that_drift(1601.5, 5000), counts_that_drift(1602.4, 3000), counts_that_drift(1600.9, 7000)]
    at = m.knots(counts, 60)
    held = np.r_[0, np.cumsum(counts)]
    placed = np.interp(held, held[at], at)
    assert len(at) > 2
    assert np.abs(placed - np.arange(len(held))).max() * FRAME <= m.SPREAD_SECONDS


@pytest.mark.parametrize('codec, name', [('aac', 'copy.mp4'), ('pcm_s16le', 'copy.mkv')])
@pytest.mark.parametrize('per_frame', [1, 2])
def test_sound_is_heard_with_its_own_pictures(two_clocks, tmp_path, codec, name, per_frame):
    plan = tool('plan', two_clocks)
    assert plan.returncode == 0, plan.stderr
    out = tmp_path / name
    ffmpeg('-i', two_clocks, '-vf', f'bwdif=mode={per_frame - 1}', '-af', plan.stdout.strip(),
           '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', codec, out)
    checked = tool('check', '--pictures-per-frame', per_frame, out, two_clocks)
    assert checked.returncode == 0, checked.stderr
    assert f'at each of {300 * per_frame} pictures' in checked.stdout
    # The click sits about 200 samples into its frame's sound.
    assert np.abs(heard_clicks(out) - 200 / 48000).max() < 0.006
    passed, errors = av_sync_check.check(str(out), str(two_clocks), 0.0, 'encoded')
    assert not errors, errors


def test_headers_that_disagree_do_not_mislead_the_filter_or_the_check(two_clocks, tmp_path):
    # FFmpeg takes the first header it finds in a frame; the other nine say otherwise.
    path = tmp_path / 'conflict.dv'
    path.write_bytes(two_clocks.read_bytes())
    set_counts(path, [1602] * 300, sequences=range(1, 10))
    counts = m.read_counts(str(path))[0]
    assert list(counts[:150]) == [1585] * 150 and list(counts[150:]) == [1618] * 150
    out = tmp_path / 'copy.mp4'
    ffmpeg('-i', path, '-vf', 'bwdif=mode=1', '-af', tool('plan', path).stdout.strip(),
           '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', out)
    checked = tool('check', '--pictures-per-frame', 2, out, path)
    assert checked.returncode == 0, checked.stderr
    assert np.abs(heard_clicks(out) - 200 / 48000).max() < 0.006
    # A copy timed from the majority of the headers is out of place, and refused.
    majority = m.audio_filter(np.array([1602] * 300), 60)
    ffmpeg('-i', path, '-vf', 'bwdif=mode=1', '-af', majority,
           '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', out)
    assert np.abs(heard_clicks(out)).max() > 0.040
    assert tool('check', '--pictures-per-frame', 2, out, path).returncode == 1


def test_sound_timed_by_counting_samples_is_refused(two_clocks, tmp_path):
    out = tmp_path / 'counted.mp4'
    ffmpeg('-i', two_clocks, '-vf', 'bwdif=mode=1', '-af', 'asetpts=N/SR/TB',
           '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', out)
    checked = tool('check', '--pictures-per-frame', 2, out, two_clocks)
    assert checked.returncode == 1
    assert 'A/V placement verification failed' in checked.stderr and 'early' in checked.stderr
    # What the check calculates is what is heard: about 52 ms by the join.
    assert heard_clicks(out).min() < -0.040


def test_pcm_samples_are_unchanged(two_clocks, tmp_path):
    out = tmp_path / 'copy.mkv'
    ffmpeg('-i', two_clocks, '-map', '0:a', '-af', tool('plan', two_clocks).stdout.strip(), '-c:a', 'pcm_s16le', out)

    def samples(path):
        return subprocess.run(['ffmpeg', '-v', 'error', '-i', str(path), '-map', '0:a', '-c', 'copy',
                               '-f', 's16le', '-'], capture_output=True, check=True).stdout
    assert samples(out) == samples(two_clocks) and len(samples(out)) == (1585 + 1618) * 150 * 4


def test_dv_in_a_container_keeps_its_own_offset(two_clocks, tmp_path):
    wrapped = tmp_path / 'late.mkv'
    ffmpeg('-i', two_clocks, '-itsoffset', '0.2', '-i', two_clocks, '-map', '0:v', '-map', '1:a', '-c', 'copy', wrapped)
    plan = tool('plan', wrapped)
    assert plan.returncode == m.NOT_APPLICABLE and plan.stdout == ''
    assert 'not raw DV' in plan.stderr


def test_a_frame_without_sound_is_left_to_ffmpeg(two_clocks, tmp_path):
    data = bytearray(two_clocks.read_bytes()[:20 * 120000])
    for sequence in range(10):
        pack = 7 * 120000 + sequence * 12000 + (483 if sequence % 2 else 4323)
        data[pack:pack + 5] = b'\xff' * 5
    path = tmp_path / 'hole.dv'
    path.write_bytes(data)
    plan = tool('plan', path)
    assert plan.returncode == m.NOT_APPLICABLE
    assert 'frame 7 has no sound of its own' in plan.stderr


def test_a_saved_index_is_not_used_for_a_changed_dv(two_clocks, tmp_path):
    path, index = tmp_path / 'a.dv', tmp_path / 'counts.npz'
    path.write_bytes(two_clocks.read_bytes()[:20 * 120000])
    assert len(m.read_counts(str(path), str(index))[0]) == 20
    path.write_bytes(two_clocks.read_bytes()[:10 * 120000])
    assert len(m.read_counts(str(path), str(index))[0]) == 10


@pytest.mark.parametrize('script, options, line', [
    ('enhance_video.sh', ['--profile', 'balanced', '--scale', '1'], 'at each of 600 pictures'),
    ('enhance_video.sh', ['--profile', 'balanced', '--scale', '1', '--audio', 'pcm'], 'at each of 600 pictures'),
    ('create_daily_dv_distribution.sh', [], 'at each of 600 pictures'),
])
def test_the_encoders_time_and_check_raw_dv(two_clocks, tmp_path, script, options, line):
    if script == 'enhance_video.sh':
        out_dir = tmp_path / 'out'
        out_dir.mkdir()
        command = [two_clocks, *options, '--output-dir', out_dir]
    else:
        # The day's two clips are the two recordings, each with its own clock.
        day = tmp_path / '20200102'
        day.mkdir()
        data = two_clocks.read_bytes()
        (day / 'dv.20200102-010000.dv').write_bytes(data[:150 * 120000])
        (day / 'dv.20200102-020000.dv').write_bytes(data[150 * 120000:])
        command = ['-o', tmp_path / 'day.mp4', day]
    r = subprocess.run([str(ROOT / 'video_processing' / script), *map(str, command[:1]), '--preset', 'ultrafast',
                        '--yes', *map(str, command[1:])] if script == 'enhance_video.sh' else
                       [str(ROOT / 'video_processing' / script), '--preset', 'ultrafast', '--yes', *map(str, command)],
                       capture_output=True, text=True, cwd=tmp_path)
    assert r.returncode == 0, r.stdout[-3000:] + r.stderr[-3000:]
    assert 'timed from the DV frame that holds it' in r.stdout
    assert 'A/V placement: verified' in r.stdout and line in r.stdout
    made = next(p for p in tmp_path.rglob('*') if p.suffix in ('.mp4', '.mkv'))
    assert np.abs(heard_clicks(made) - 200 / 48000).max() < 0.006
