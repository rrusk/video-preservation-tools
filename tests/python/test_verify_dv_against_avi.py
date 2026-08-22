"""verify_dv_against_avi.py: what the AVI frames no DV holds are reported to
contain. The decode is stubbed, so layouts FFmpeg cannot write (a second audio
stream, a failed decode) are covered too. No media or archive access."""
import importlib.util
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('verify_dv_against_avi', ROOT / 'dv/verify_dv_against_avi.py')
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)

SAMPLES = 1601


def frame():
    """An NTSC DV frame whose AAUX source packs say it carries SAMPLES samples at 48 kHz."""
    buf = bytearray(120000)
    for s in range(10):
        for blk in v.AUDIO_BLOCKS:
            at = s * v.SEQ_BYTES + blk * v.DIF + 3
            buf[at:at + 5] = bytes([0x50, 0xC0 | (SAMPLES - 1580), 0x30, 0x00, 0x00])
    return bytes(buf)


def measure(n, luma, streams, first=0):
    """Feed n frames at AVI frames first.. with a stubbed decode; describe them."""
    u = v.Uncovered(v.Layout(120000))
    u.decode = lambda blob: (luma, streams)
    for i in range(n):
        u.feed(first + i, frame())
    return u.describe(first, first + n - 1)


FLAT = bytes(5400)                               # a uniform picture
BUSY = bytes(range(256)) * 21 + bytes(24)        # a picture with detail


def silence(n, channels=2):
    return bytes(n * SAMPLES * channels * 2)


def test_flat_pictures_and_silence_in_every_stream():
    r = measure(3, FLAT * 3, [(2, silence(3)), (2, silence(3))])
    assert (r['flat'], r['silent'], r['active'], r['audio_unknown']) == (3, 3, None, 0)


def test_sound_in_the_second_stream_is_sound():
    loud = bytearray(silence(3))
    loud[SAMPLES * 4 + 10] = 7                   # the second frame, second stream
    r = measure(3, FLAT * 3, [(2, silence(3)), (2, bytes(loud))])
    assert r['silent'] == 2 and r['active'] == [1, 1]


def test_a_stream_of_the_wrong_length_is_unknown_not_silent():
    # Four channels decoded where the counts were read as stereo would shift
    # every frame's slice; the length check refuses it instead.
    r = measure(3, FLAT * 3, [(2, silence(3, channels=4))])
    assert r['silent'] == 0 and r['audio_unknown'] == 3


def test_a_failed_audio_decode_is_unknown():
    r = measure(2, FLAT * 2, [(2, None)])
    assert r['silent'] == 0 and r['audio_unknown'] == 2
    r = measure(2, FLAT * 2, None)
    assert r['audio_unknown'] == 2


def test_a_failed_picture_decode_is_unknown():
    r = measure(2, None, [(2, silence(2))])
    assert r['flat'] == 0 and r['picture_unknown'] == 2 and r['active'] is None
    r = measure(2, FLAT, [(2, silence(2))])      # one picture short of two
    assert r['picture_unknown'] == 2


def test_picture_detail_is_active():
    r = measure(3, FLAT + BUSY + FLAT, [(2, silence(3))], first=100)
    assert r['flat'] == 2 and r['active'] == [101, 101]


def test_the_tally_is_per_range_not_per_frame():
    u = v.Uncovered(v.Layout(120000))
    u.decode = lambda blob: (FLAT * (len(blob) // 120000), [(2, silence(len(blob) // 120000))])
    for i in list(range(0, 700)) + list(range(5000, 5400)):
        u.feed(i, frame())
    u.flush()
    assert [(t['first'], t['last']) for t in u.ranges] == [(0, 699), (5000, 5399)]
    assert u.describe(0, 699)['flat'] == 700 and u.describe(5000, 5399)['silent'] == 400
