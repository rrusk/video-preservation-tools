"""dv_recording_time.py: a real date, a blank pack and the DV muxer's
1970-01-01 default are three different findings. Synthetic raw DV frames; no
media or archive access."""
import importlib.util
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/dv_recording_time.py'
spec = importlib.util.spec_from_file_location('dv_recording_time', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

DATE_1995 = bytes([0xff, 0x28, 0x08, 0x95])       # 1995-08-28: day, month, year in BCD
TIME_1995 = bytes([0xff, 0x30, 0x15, 0x14])       # 14:15:30
DATE_1970 = bytes([0xff, 0xc1, 0x01, 0x70])       # the DV muxer's default
BLANK = b'\xff\xff\xff\xff'


def frame(packs):
    """One NTSC raw DV frame whose date and time packs hold `packs`:
    {source: (date bytes, time bytes)}; a source left out has no packs."""
    buf = bytearray(m.FRAME_BYTES_525_60)
    buf[0:3] = bytes([0x1F, 0x07, 0x00])           # header DIF block ID: a raw DV frame
    seen = dict.fromkeys(m.SOURCES, 0)
    for source, offset in m._pack_positions(0, m.SEQUENCES_525_60):
        if source not in packs:
            continue
        date, time = packs[source]
        date_id, time_id = m.SOURCE_PACK_IDS[source]
        # Alternate date and time packs through each source's own positions.
        pack = bytes([date_id]) + date if seen[source] % 2 == 0 else bytes([time_id]) + time
        seen[source] += 1
        buf[offset:offset + 5] = pack
    return bytes(buf)


def run(tmp_path, packs):
    path = tmp_path / 'capture.dv'
    path.write_bytes(frame(packs))
    out = subprocess.run(['python3', str(TOOL), str(path)], capture_output=True, text=True)
    assert out.returncode == 0, out.stderr
    return out.stdout.rstrip('\n').split('\t')


def test_a_real_date_is_reported_from_every_source(tmp_path):
    _, when, sources, note = run(tmp_path, {s: (DATE_1995, TIME_1995) for s in m.SOURCES})
    assert when == '1995-08-28 14:15:30'
    assert sources == 'AAUX,SSYB,VAUX'
    assert note == ''


def test_blank_packs_say_nothing_was_written(tmp_path):
    _, when, _, note = run(tmp_path, {s: (BLANK, BLANK) for s in m.SOURCES})
    assert when == ''
    assert note.split(';')[1:] == ['packs_blank=VAUX,SSYB,AAUX']


def test_the_muxer_default_is_named_not_reported_as_missing(tmp_path):
    # A DV muxed with -map 0:v: VAUX and SSYB rewritten, AAUX left blank.
    _, when, _, note = run(tmp_path, {'VAUX': (DATE_1970, TIME_1995), 'SSYB': (DATE_1970, TIME_1995),
                                      'AAUX': (BLANK, BLANK)})
    assert when == ''
    parts = note.split(';')
    assert parts[0].startswith('unresolved_missing_after_')
    assert parts[1:] == ['packs_1970=VAUX,SSYB', 'packs_blank=AAUX']


def test_a_real_date_beside_the_muxer_default_keeps_both_findings(tmp_path):
    # A Digital8 DV muxed with -map 0:v: the audio still carries the recording.
    _, when, sources, note = run(tmp_path, {'VAUX': (DATE_1970, TIME_1995), 'SSYB': (DATE_1970, TIME_1995),
                                            'AAUX': (DATE_1995, TIME_1995)})
    assert when == '1995-08-28 14:15:30'
    assert sources == 'AAUX'
    assert note == 'packs_1970=VAUX,SSYB'


def test_unset_dates_ignores_a_source_with_no_date_pack():
    found = m.inspect_frame(frame({'VAUX': (DATE_1970, TIME_1995)}), m.SEQUENCES_525_60)
    assert m.unset_dates(found) == {'VAUX': '1970'}
