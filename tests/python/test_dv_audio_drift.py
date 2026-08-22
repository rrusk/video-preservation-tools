"""dv_audio_drift.py: the offset of a continuous audio track from the picture,
from each frame's AAUX sample count. Synthetic raw DV frames; no media or
archive access."""
import importlib.util
import json
import subprocess
from pathlib import Path

import pytest
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/dv_audio_drift.py'
spec = importlib.util.spec_from_file_location('dv_audio_drift', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

NTSC = 1001 / 30000


def frame(samples, pal=False, pack=True, rate_code=0):
    """One raw DV frame whose AAUX source packs say it carries `samples`
    samples at the rate `rate_code` names (0: 48 kHz, 2: 32 kHz)."""
    size, seqs = (144000, 12) if pal else (120000, 10)
    buf = bytearray(size)
    buf[0:4] = bytes([0x1F, 0x07, 0x00, 0xBF if pal else 0x3F])   # header DIF block; DSF bit set for PAL
    if pack:
        minimum = m.MINIMUM[(50 if pal else 60, m.RATES[rate_code])]
        for s in range(seqs):
            for blk in m.AUDIO_BLOCKS:
                at = s * m.SEQ_BYTES + blk * m.DIF + 3
                buf[at:at + 5] = bytes([0x50, 0xC0 | (samples - minimum), 0x30, 0x20 if pal else 0x00,
                                        rate_code << 3])
    return bytes(buf)


def write(tmp_path, counts, **kw):
    path = tmp_path / 'capture.dv'
    path.write_bytes(b''.join(frame(n, **kw) for n in counts))
    return path


def test_audio_that_keeps_to_the_picture_does_not_drift(tmp_path):
    # 1600, 1602, 1602, 1602, 1602: exactly 8008 samples per 5 NTSC frames.
    r = m.drift(str(write(tmp_path, [1600, 1602, 1602, 1602, 1602] * 60)))
    assert r['offset_end_ms'] == pytest.approx(0.0, abs=1e-6)
    assert r['mean_samples'] == pytest.approx(1601.6)
    assert 'keeps to the picture' in m.report(r)


def test_a_short_count_runs_the_track_early(tmp_path):
    # 1601 every frame: 0.6 samples short of 1601.6 each frame.
    n = 900
    r = m.drift(str(write(tmp_path, [1601] * n)))
    expected = (n * NTSC - n * 1601 / 48000) * 1000
    assert r['offset_end_ms'] == pytest.approx(expected)
    assert r['offset_end_ms'] > 0
    assert r['offset_per_hour_ms'] == pytest.approx(expected / (n * NTSC) * 3600)
    assert 'drifts from the picture' in m.report(r)


def test_a_long_count_runs_the_track_late(tmp_path):
    r = m.drift(str(write(tmp_path, [1603] * 300)))
    assert r['offset_end_ms'] < 0


def test_pal_uses_its_own_frame_and_minimum(tmp_path):
    # 1920 samples per 1/25 s frame at 48 kHz: exact.
    r = m.drift(str(write(tmp_path, [1920] * 100, pal=True)))
    assert r['nominal_samples'] == pytest.approx(1920)
    assert r['offset_end_ms'] == pytest.approx(0.0, abs=1e-6)


def test_a_jump_is_named_and_located(tmp_path):
    r = m.drift(str(write(tmp_path, [1602] * 10 + [1640] + [1602] * 10)))
    assert r['odd_frames'] == 1 and r['odd_first'] == [(10, 1640)]
    assert 'a jump, not drift; frame 10 (1640)' in m.report(r)


def test_a_frame_without_a_source_pack_leaves_the_duration_unknown(tmp_path):
    # Counting it as silence would invent an offset of a whole frame.
    path = tmp_path / 'capture.dv'
    path.write_bytes(frame(1601) + frame(1601, pack=False) + frame(1601))
    out = subprocess.run(['python3', str(TOOL), str(path)], capture_output=True, text=True)
    assert out.returncode == 1
    assert '1 frame(s) without an AAUX source pack (first: 1), so the audio duration is unknown' in out.stdout


def test_each_frame_counts_at_its_own_rate(tmp_path):
    # 1601 samples at 48 kHz, then 1068 at 32 kHz: each close to its frame.
    path = tmp_path / 'capture.dv'
    path.write_bytes(frame(1601) + frame(1068, rate_code=2))
    r = m.drift(str(path))
    expected = (2 * NTSC - 1601 / 48000 - 1068 / 32000) * 1000
    assert r['offset_end_ms'] == pytest.approx(expected)
    assert r['rates_seen'] == [32000, 48000]
    assert 'each frame is measured at its own rate' in m.report(r)


def test_a_truncated_file_is_unreadable(tmp_path):
    path = tmp_path / 'capture.dv'
    path.write_bytes(b''.join(frame(1601) for _ in range(5)) + b'\x00')
    out = subprocess.run(['python3', str(TOOL), str(path)], capture_output=True, text=True)
    assert out.returncode == 1 and 'truncated: 1 bytes after frame 4' in out.stdout


def test_a_frame_that_is_not_dv_is_unreadable(tmp_path):
    path = tmp_path / 'capture.dv'
    path.write_bytes(frame(1601) + bytes(120000) + frame(1601))
    out = subprocess.run(['python3', str(TOOL), str(path)], capture_output=True, text=True)
    assert out.returncode == 1 and 'frame 1 does not start with a DV header' in out.stdout


def test_video_that_is_not_dv_is_refused(tmp_path):
    # The data muxer would pass any codec's packets through as if they were DV.
    path = tmp_path / 'h264.mkv'
    made = subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=s=320x240:r=30',
                           '-t', '8', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', str(path)], capture_output=True)
    assert made.returncode == 0, made.stderr
    out = subprocess.run(['python3', str(TOOL), str(path)], capture_output=True, text=True)
    assert out.returncode == 1 and "not a DV stream (video codec 'h264'" in out.stdout


def test_a_file_named_like_an_option_follows_double_dash(tmp_path):
    path = tmp_path / '-odd.dv'
    path.write_bytes(b''.join(frame(n) for n in [1600, 1602, 1602, 1602, 1602]))
    out = subprocess.run(['python3', str(TOOL), '--json', '--', str(path)], capture_output=True, text=True,
                         cwd=tmp_path)
    assert out.returncode == 0, out.stderr
    assert json.loads(out.stdout)['frames'] == 5
    bad = subprocess.run(['python3', str(TOOL), '-odd.dv'], capture_output=True, text=True, cwd=tmp_path)
    assert bad.returncode == 2


def timing_tracks(counts, stretched=False, shift=0, skip=1024, leading=0):
    packets = int(sum(counts)/1024)+5
    sample = np.arange(packets)*1024-skip
    pts = sample/48000 if not stretched else sample/counts[0]*NTSC
    return [{"type": "audio", "pts": pts+shift, "media_start": skip, "timescale": 48000},
            {"type": "video", "pts": np.arange(2*len(counts)+leading)*NTSC/2, "timescale": 60000}]


def test_copy_comparison_uses_aac_packet_spacing_instead_of_duration_as_sample_count():
    counts = np.array([1601]*3000)
    continuous = m.compare_timing(counts, 48000, 60, timing_tracks(counts))
    timed = m.compare_timing(counts, 48000, 60, timing_tracks(counts, stretched=True))
    assert continuous['added_error_ms'][-1] < -37
    assert max(abs(timed['added_error_ms'])) < .02


def test_copy_comparison_distinguishes_discarded_priming_and_positive_edit():
    counts = np.array([1600, 1602, 1602, 1602, 1602]*20)
    tracks = timing_tracks(counts, shift=NTSC, skip=0, leading=2)
    r = m.compare_timing(counts, 48000, 60, tracks, leading=2, content_delay=1024)
    assert r['added_error_ms'][0] == pytest.approx(1024/48)
    assert max(abs(r['added_error_ms']-1024/48)) < .04


def test_unknown_picture_correspondence_is_refused():
    counts = np.array([1601]*10)
    with pytest.raises(ValueError, match='picture count'):
        m.compare_timing(counts, 48000, 60, timing_tracks(counts, leading=1))


def test_an_edit_cannot_hide_required_samples(tmp_path):
    from fractions import Fraction
    counts = np.array([1601]*20)
    tracks = timing_tracks(counts)
    tracks[0].update(edit_duration=Fraction(1, 10), edit_offset=Fraction(-1024, 48000))
    with pytest.raises(ValueError, match="outside.*visible edit"):
        m.compare_timing(counts, 48000, 60, tracks)


def test_explicit_picture_map_follows_missing_frames_and_exposes_coverage():
    counts = np.array([1600,1602,1602,1602,1602]*4)
    tracks = timing_tracks(counts, skip=0)
    # Two leading copies, then source fields with one whole DV frame missing.
    mapping = np.r_[-1,-1,np.arange(4),np.arange(6,40)]
    tracks[1]['pts'] = np.arange(len(mapping))*NTSC/2
    result = m.mapped_timing(counts,48000,60,tracks,mapping)
    assert result['unmapped_pictures'] == 2
    assert result['dv_fields_without_picture'] == 2
    assert np.isnan(result['added_error_ms'][:2]).all()
    assert result['added_error_ms'][6] == pytest.approx(0,abs=.04)
    tracks[0].update(edit_offset=0,edit_duration=.1)
    short = m.mapped_timing(counts,48000,60,tracks,mapping)
    assert short['pictures_without_audio_coverage'] > 0


def test_reference_sample_rounding_is_not_added_error():
    counts=np.array([1600,1602,1602,1602,1602]*10)
    result=m.compare_timing(counts,48000,60,timing_tracks(counts))
    # On a continuous copy clock both fields of a frame have the same added
    # error, even when the chosen middle sample is not exactly at field time.
    assert result['added_error_ms'][::2]==pytest.approx(result['added_error_ms'][1::2],abs=1e-9)
    mapped=m.mapped_timing(counts,48000,60,timing_tracks(counts),np.arange(len(counts)*2))
    assert mapped['added_error_ms']==pytest.approx(result['added_error_ms'],abs=1e-9)
