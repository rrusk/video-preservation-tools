"""The alignment kept beside the media, and a comparison session's copy of it."""
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/alignment_sidecar.py'
spec = importlib.util.spec_from_file_location('alignment_sidecar', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


@pytest.fixture(autouse=True)
def isolated_cache(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path / "cache"))


def media(tmp_path):
    """A DVD transfer and its DV capture, the DVD's sidecar describing both."""
    dvd, dv = tmp_path / 'dvd' / 'tape_trimmed.mpg', tmp_path / 'dv' / 'tape.dv'
    for f, size in ((dvd, 300), (dv, 1200)):
        f.parent.mkdir()
        f.write_bytes(b'x' * size)
    sidecar = tmp_path / 'dvd' / 'tape_trimmed.annotations' / 'alignment.json'
    sidecar.parent.mkdir()
    write(sidecar, offset=-1.25, points=[(100.0, -1.25), (4000.0, -1.5)], left=dvd, right=dv)
    return dvd, dv, sidecar


def write(path, offset, points, left, right, sizes=True):
    data = {'left_file': str(left), 'right_file': str(right), 'offset': offset, 'aligned_at_secs': points[0][0],
            'offset_points': [{'secs': s, 'offset': o, 'saved_by': 'blink_compare.sh'} for s, o in points]}
    if sizes:
        data.update(left_file_size=left.stat().st_size, right_file_size=right.stat().st_size)
    path.write_text(json.dumps(data))


def cli(*args):
    return subprocess.run(['python3', str(TOOL), *map(str, args)], text=True, capture_output=True)


def test_the_sidecar_of_either_input_is_found_in_its_orientation(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    assert m.find(str(dvd), str(dv)) == (str(sidecar), 'same')
    assert m.find(str(dv), str(dvd)) == (str(sidecar), 'reversed')     # found from the DVD's folder either way
    result = cli('find', dvd, dv)
    assert result.returncode == 0 and result.stdout == f'{sidecar}\tsame\n'
    other = tmp_path / 'dv' / 'other.dv'
    other.write_bytes(b'y')
    assert m.find(str(dvd), str(other)) is None                          # describes another pair
    assert cli('find', dvd, other).stdout == ''


def test_a_copy_of_the_media_elsewhere_finds_the_sidecar_beside_it(tmp_path):
    # A mirror of the archive keeps the paths the alignment was made with;
    # the files beside the sidecar are named alike and the same size.
    dvd, dv, sidecar = media(tmp_path)
    mirror = tmp_path / 'mirror'
    (mirror / 'tape_trimmed.annotations').mkdir(parents=True)
    for f in (dvd, dv):
        (mirror / f.name).write_bytes(f.read_bytes())
    (mirror / 'tape_trimmed.annotations' / 'alignment.json').write_text(sidecar.read_text())
    assert m.find(str(mirror / dvd.name), str(mirror / dv.name)) == \
        (str(mirror / 'tape_trimmed.annotations' / 'alignment.json'), 'same')


def test_a_sidecar_recorded_at_another_size_is_not_used(tmp_path, capsys):
    dvd, dv, sidecar = media(tmp_path)
    dvd.write_bytes(b'x' * 299)                                          # trimmed since
    assert m.find(str(dvd), str(dv)) is None
    assert 'or another (trimmed or rebuilt since?)' in capsys.readouterr().err
    write(sidecar, -1.25, [(100.0, -1.25)], dvd, dv, sizes=False)        # no sizes: nothing tells the timeline
    assert m.find(str(dvd), str(dv)) is None
    assert 'records no size' in capsys.readouterr().err
    data = json.loads(sidecar.read_text())
    sidecar.write_text(json.dumps({**data, 'left_file_size': dvd.stat().st_size}))   # one side only
    assert m.find(str(dvd), str(dv)) is None


def test_two_inputs_named_alike_are_told_apart_by_path(tmp_path):
    # Two captures named tape.mp4 in different folders, the sidecar beside
    # the first: given the other way round it is found reversed, by path,
    # not taken for a stale record of the same names.
    a, b = tmp_path / 'one' / 'tape.mp4', tmp_path / 'two' / 'tape.mp4'
    for f, size in ((a, 100), (b, 200)):
        f.parent.mkdir()
        f.write_bytes(b'x' * size)
    sidecar = tmp_path / 'one' / 'tape.annotations' / 'alignment.json'
    sidecar.parent.mkdir()
    write(sidecar, 0.5, [(10.0, 0.5)], a, b)
    assert m.find(str(a), str(b)) == (str(sidecar), 'same')
    assert m.find(str(b), str(a)) == (str(sidecar), 'reversed')
    b.write_bytes(b'x' * 100)                                            # alike in size too: the paths decide
    write(sidecar, 0.5, [(10.0, 0.5)], a, b)
    assert m.find(str(b), str(a)) == (str(sidecar), 'reversed')
    # One file named by path and the other only by name (a copy elsewhere):
    # the path decides, not the tie of two names.
    c = tmp_path / 'three' / 'tape.mp4'
    c.parent.mkdir()
    c.write_bytes(b'x' * 100)
    write(sidecar, 0.5, [(10.0, 0.5)], b, c)                             # made of two/ beside three/
    assert m.find(str(a), str(b)) == (str(sidecar), 'reversed')          # b on the right is its left file
    assert m.find(str(b), str(a)) == (str(sidecar), 'same')


def test_a_session_starts_from_a_copy_and_keeps_it_until_the_sidecar_changes(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    session = tmp_path / 'session'
    session.mkdir()
    before = sidecar.read_bytes()
    said = m.seed(str(sidecar), str(session))
    assert said[0].startswith(f'  Alignment: copied from {sidecar} (2 point(s))')
    copy = session / 'alignment.json'
    assert json.loads(copy.read_text()) == json.loads(before)
    # A save in the session lasts while the sidecar stands as it was.
    data = json.loads(copy.read_text())
    data['offset_points'].append({'secs': 2000.0, 'offset': -1.3, 'saved_by': 'dual_compare.sh 1.0.0 mpv-nudge'})
    copy.write_text(json.dumps(data))
    assert m.seed(str(sidecar), str(session)) == [f"  Alignment: this session's copy of {sidecar}"]
    assert len(json.loads(copy.read_text())['offset_points']) == 3
    # A corrected sidecar replaces the copy; the copy is kept, its own point counted.
    write(sidecar, -1.2, [(100.0, -1.2), (4000.0, -1.5)], dvd, dv)
    said = m.seed(str(sidecar), str(session))
    assert any('kept as alignment.json.prev (2 point(s) the sidecar does not have)' in s for s in said)
    assert json.loads(copy.read_text())['offset'] == -1.2
    assert len(json.loads((session / 'alignment.json.prev').read_text())['offset_points']) == 3
    assert json.loads((session / m.SOURCE).read_text())['sidecar'] == str(sidecar.resolve())


def test_a_session_alignment_that_already_matches_is_not_retired(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    session = tmp_path / 'session'
    session.mkdir()
    (session / 'alignment.json').write_text(sidecar.read_text())        # copied by hand
    m.seed(str(sidecar), str(session))
    assert not (session / 'alignment.json.prev').exists()
    assert (session / m.SOURCE).is_file()


def test_a_reversed_sidecar_is_copied_for_the_exchanged_sides(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    session = tmp_path / 'session'
    session.mkdir()
    result = cli('seed', sidecar, session, '--reversed')
    assert result.returncode == 0 and 'left/right exchanged' in result.stdout
    copy = json.loads((session / 'alignment.json').read_text())
    assert copy['left_file'] == str(dv) and copy['right_file'] == str(dvd)
    assert copy['left_file_size'] == 1200 and copy['offset'] == 1.25
    assert [(p['secs'], p['offset']) for p in copy['offset_points']] == [(101.25, 1.25), (4001.5, 1.5)]
    # Exchanged back, it is the sidecar again.
    assert [(p['secs'], p['offset']) for p in m.mirrored(copy)['offset_points']] == [(100.0, -1.25), (4000.0, -1.5)]
    # The same sidecar copied unexchanged is another copy.
    assert m.seed(str(sidecar), str(session))[0].startswith('  Alignment: copied from')


def test_an_annotations_folder_is_refused_as_a_session(tmp_path):
    # A session saves into its alignment.json: in the annotations folder
    # that is the sidecar, which nothing here may write.
    dvd, dv, sidecar = media(tmp_path)
    before = sidecar.read_bytes()
    for args in (('session-folder', sidecar.parent), ('prepare', sidecar.parent, dvd, dv),
                 ('seed', sidecar, sidecar.parent)):
        result = cli(*args)
        assert result.returncode == 1 and 'annotations folder' in result.stderr, args
    other = tmp_path / 'dv' / 'tape.annotations'                         # the other input's, holding no sidecar
    other.mkdir()
    assert cli('prepare', other, dvd, dv).returncode == 1
    assert sidecar.read_bytes() == before and sorted(p.name for p in sidecar.parent.iterdir()) == ['alignment.json']
    assert cli('session-folder', tmp_path / 'session').returncode == 0


def test_a_session_alignment_of_files_since_changed_is_retired(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    session = tmp_path / 'session'
    session.mkdir()
    assert m.prepare(str(session), str(dvd), str(dv))[0].startswith('  Alignment: copied from')
    assert m.prepare(str(session), str(dvd), str(dv)) == [f"  Alignment: this session's copy of {sidecar}"]
    dv.write_bytes(b'v' * 1100)                                          # the capture rebuilt: sidecar and copy stale
    said = m.prepare(str(session), str(dvd), str(dv))
    assert len(said) == 1 and 'no longer describes these files' in said[0] and '1200 bytes' in said[0]
    assert not (session / 'alignment.json').exists() and (session / 'alignment.json.prev').is_file()
    # A session alignment that records no sizes -- an --aligned one -- is kept.
    (session / 'alignment.json').write_text(json.dumps({'offset': 0}))
    assert m.prepare(str(session), str(dvd), str(dv)) == []
    assert (session / 'alignment.json').is_file()


def test_a_wrong_call_prints_the_usage():
    result = cli('find', 'only-one')
    assert result.returncode == 2 and 'alignment_sidecar.py seed SIDECAR SESSION_DIR' in result.stderr


def blinked(path, at):
    """The alignment at `path` with a blink_compare.sh point saved at `at`."""
    data = json.loads(path.read_text())
    data['offset_points'].append({'secs': 50.0, 'offset': -1.25, 'saved_at': at,
                                  'saved_by': 'blink_compare.sh, survey_01'})
    path.write_text(json.dumps(data))


def test_sizes_left_behind_by_a_rebuild_are_recorded_where_a_blink_since_vouches(tmp_path):
    dvd, dv, sidecar = media(tmp_path)
    dvd.write_bytes(b'x' * 310)                                          # rebuilt: another size
    result = cli('record-sizes', sidecar)                                # no blink at all
    assert result.returncode == 1 and 'no blink has measured it' in result.stdout
    blinked(sidecar, '2026-09-01T10:00:00Z')                             # a blink of the file before
    result = cli('record-sizes', sidecar)
    assert result.returncode == 1 and 'changed' in result.stdout and 'after the last blink' in result.stdout
    assert json.loads(sidecar.read_text())['left_file_size'] == 300
    blinked(sidecar, '2099-01-01T00:00:00Z')                             # one made since
    before = sidecar.read_bytes()
    result = cli('record-sizes', sidecar)
    assert result.returncode == 0 and 'left 300 -> 310' in result.stdout
    data = json.loads(sidecar.read_text())
    assert (data['left_file_size'], data['right_file_size']) == (310, 1200)
    (backup,) = sidecar.parent.glob('alignment.json.bak-sizes-*')
    assert backup.read_bytes() == before
    assert m.find(str(dvd), str(dv)) == (str(sidecar), 'same')           # found again
    result = cli('record-sizes', sidecar)
    assert result.returncode == 0 and 'sizes already current' in result.stdout
    dvd.write_bytes(b'x' * 320)
    blinked(sidecar, '2099-01-02T00:00:00Z')
    cli('record-sizes', sidecar)
    assert backup.read_bytes() == before                                 # a backup is never overwritten



def derivatives(tmp_path):
    """The DVD and DV of media(), their sidecar with three nodes, and an
    enhanced copy of each: the DVD's made by a run that lists it, the
    capture's in enhanced/ beside it."""
    dvd, dv, sidecar = media(tmp_path)
    write(sidecar, -1.25, [(100.0, -1.25), (2000.0, -1.4), (4000.0, -1.5)], dvd, dv)
    run = tmp_path / 'dvd' / 'enhanced' / 'non-ai' / 'batch'
    (run / 'videos').mkdir(parents=True)
    (run / 'run.json').write_text(json.dumps({'sources': [str(dvd)]}))
    dvd_made = run / 'videos' / 'tape_trimmed_balanced_60fps.mp4'
    dv_made = tmp_path / 'dv' / 'enhanced' / 'tape_mask8_x2plus.mp4'
    dv_made.parent.mkdir()
    for f, size in ((dvd_made, 500), (dv_made, 700)):
        f.write_bytes(b'z' * size)
    return dvd, dv, sidecar, dvd_made, dv_made


def measured(monkeypatch, timelines):
    """Stands in for the measurement: `timelines` maps a file's name to its
    (shift, rate); the files measured are listed in the result."""
    calls = []

    def measure(source, made):
        calls.append(Path(made).name)
        if Path(made).name not in timelines:
            raise ValueError(f'{Path(made).name} matched {Path(source).name} at 0 of 7 places')
        shift, rate = timelines[Path(made).name]
        stamp = m.derivative_timeline.stamp
        return {'file': made, 'size': Path(made).stat().st_size, 'stamp': stamp(made), 'source': source,
                'source_size': Path(source).stat().st_size, 'source_stamp': stamp(source), 'shift': shift,
                'rate': rate, 'length': 5000.0, 'measured_by': f'derivative_timeline.py {m.derivative_timeline.__version__}'}
    monkeypatch.setattr(m.derivative_timeline, 'measure', measure)
    return calls


def player_model(alignment, secs):
    """The offset dual_compare.sh's drift model reads from an alignment at
    `secs` on the left file."""
    text = (ROOT / 'compare/dual_compare.sh').read_text()
    helper = re.search(r'cat > "\$OFFSET_HELPER" << .PYEOF.\n(.*?)\nPYEOF', text, re.S).group(1)
    ns = {}
    exec(helper.split('# A malformed point')[0], ns)
    return ns['model'](ns['nodes_of'](ns['trusted_points'](alignment)), secs, alignment.get('offset', 0))


def test_discarding_a_session_keeps_derivative_measurements_cached(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    calls = measured(monkeypatch, {dvd_made.name: (0.07, 1.0), dv_made.name: (-0.0334, 1.0)})
    import shutil
    session = tmp_path / 'temporary-session'
    session.mkdir()
    m.prepare(str(session), str(dvd_made), str(dv_made))
    assert len(calls) == 2
    shutil.rmtree(session)
    session.mkdir()
    m.prepare(str(session), str(dvd_made), str(dv_made))
    assert len(calls) == 2
    # Independent validity checks still invalidate the changed derivative.
    dvd_made.write_bytes(dvd_made.read_bytes() + b'x')
    m.prepare(str(session), str(dvd_made), str(dv_made))
    assert len(calls) == 3


def test_a_sidecar_is_moved_onto_files_made_from_its_own(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    calls = measured(monkeypatch, {dvd_made.name: (0.07, 1.0), dv_made.name: (-0.0334, 0.9999975)})
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert said[0] == f'  Alignment: derived from {sidecar} (3 point(s), left/right exchanged)'
    assert any(dv_made.name in s and 'tape.dv from -0.033400 s, -12.5 ms more by its end' in s for s in said)
    copy = json.loads((session / 'alignment.json').read_text())
    assert (copy['left_file'], copy['right_file']) == (str(dv_made), str(dvd_made))
    assert (copy['left_file_size'], copy['right_file_size']) == (700, 500)
    # Each point stays on its pictures: sidecar DVD 100.0 <-> DV 101.25 is
    # DV-made (101.25 + 0.0334) / 0.9999975, DVD-made 100.0 - 0.07.
    here, there = (101.25 + 0.0334) / 0.9999975, 100.0 - 0.07
    assert copy['offset_points'][0]['secs'] == round(here, 6)
    assert copy['offset_points'][0]['offset'] == round(here - there, 6)
    assert [p['saved_by'] for p in copy['offset_points']] == ['blink_compare.sh'] * 3   # three nodes: nothing added
    # Measured once: the next session start, and a corrected sidecar, use what was kept.
    assert m.prepare(str(session), str(dv_made), str(dvd_made))[0] == \
        f"  Alignment: this session's copy, derived from {sidecar}"
    write(sidecar, -1.2, [(100.0, -1.2), (2000.0, -1.4), (4000.0, -1.5)], dvd, dv)
    said = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert said[0].startswith('  Alignment: derived from') and (session / 'alignment.json.prev').is_file()
    assert sorted(calls) == sorted([dvd_made.name, dv_made.name])
    # A file re-encoded since is measured again.
    dvd_made.write_bytes(b'z' * 510)
    m.prepare(str(session), str(dv_made), str(dvd_made))
    assert calls.count(dvd_made.name) == 2 and json.loads((session / 'alignment.json').read_text())[
        'right_file_size'] == 510


def test_a_copy_changed_at_its_size_is_measured_again_and_its_saves_stand_where_it_sits_as_before(
        tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    calls = measured(monkeypatch, {dvd_made.name: (0.07, 1.0), dv_made.name: (-0.0334, 0.9999975)})
    session = tmp_path / 'session'
    session.mkdir()
    m.prepare(str(session), str(dv_made), str(dvd_made))
    copy = json.loads((session / 'alignment.json').read_text())
    copy['offset_points'].append({'secs': 3000.0, 'offset': 1.3, 'saved_by': 'dual_compare.sh 1.0.0 mpv-nudge'})
    (session / 'alignment.json').write_text(json.dumps(copy))
    st = dvd_made.stat()
    os.utime(dvd_made, ns=(st.st_atime_ns, st.st_mtime_ns - 10**9))      # a timestamp set: the size stays
    assert m.prepare(str(session), str(dv_made), str(dvd_made))[0] == \
        f"  Alignment: this session's copy, derived from {sidecar}"
    assert calls.count(dvd_made.name) == 2                                # measured again ...
    assert len(json.loads((session / 'alignment.json').read_text())['offset_points']) == 4   # ... the save stands
    m.prepare(str(session), str(dv_made), str(dvd_made))
    assert calls.count(dvd_made.name) == 2                                # and the new measurement was kept


def test_an_input_and_a_file_made_from_another_source_use_the_sources_sidecar(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    measured(monkeypatch, {dvd_made.name: (0.07, 1.0)})
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dvd_made), str(dv))
    assert said[0] == f'  Alignment: derived from {sidecar} (3 point(s))'
    assert not any(s.strip().startswith('right:') for s in said)          # the capture is its own source
    copy = json.loads((session / 'alignment.json').read_text())
    assert [(p['secs'], p['offset']) for p in copy['offset_points']] == \
        [(99.93, -1.32), (1999.93, -1.47), (3999.93, -1.57)]
    assert copy['offset'] == -1.32 and copy['aligned_at_secs'] == 99.93


def sparse(sidecar, dvd, dv, offset, points):
    """The sidecar rewritten with `points`: (secs, offset, fields) each."""
    sidecar.write_text(json.dumps({
        'left_file': str(dvd), 'right_file': str(dv), 'offset': offset, 'aligned_at_secs': 100.0,
        'left_file_size': 300, 'right_file_size': 1200,
        'offset_points': [{'secs': secs, 'offset': off, **fields} for secs, off, fields in points]}))


def test_an_alignment_held_at_one_offset_follows_the_copies_clocks(tmp_path, monkeypatch):
    # Both players hold a scalar (or points that all carry one offset) flat;
    # on two clocks 2.5 ppm apart it moves 12.5 ms across 5000 s, a line.
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    measured(monkeypatch, {dvd_made.name: (0.07, 1.0), dv_made.name: (-0.0334, 0.9999975)})
    sparse(sidecar, dvd, dv, -1.25, [])
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert not any('NOTICE' in line for line in said)
    copy = json.loads((session / 'alignment.json').read_text())
    # DV-made t is DV -0.0334 + 0.9999975 t, DVD 1.25 earlier, DVD-made 0.07 before that.
    assert [(p['secs'], p['offset']) for p in copy['offset_points']] == \
        [(0.0, 1.3534), (2500.0, 1.35965), (5000.0, 1.3659)]
    assert copy['offset_points'][0]['saved_by'] == "alignment_sidecar.py 1.0.0, its one offset on both files' clocks"
    assert abs(player_model(copy, 3750.0) - (1.3534 + 2.5e-6 * 3750)) < 1e-6
    blink = {'extraction_revision': 'fixed-target-preroll-v2', 'saved_by': 'blink_compare.sh'}
    sparse(sidecar, dvd, dv, -1.25, [(100.0, -1.25, blink), (130.0, -1.25, blink)])
    m.prepare(str(session), str(dv_made), str(dvd_made))
    copy = json.loads((session / 'alignment.json').read_text())
    assert len(copy['offset_points']) == 5
    assert {p.get('extraction_revision') for p in copy['offset_points']} == {'fixed-target-preroll-v2'}
    assert abs(player_model(copy, 3750.0) - (1.3534 + 2.5e-6 * 3750)) < 1e-6


def test_a_sparse_alignment_keeps_its_transitions_and_says_what_drift_it_misses(tmp_path, monkeypatch):
    # Two nodes: a player holds the nearer one's offset, stepping at 2050 s.
    # Points added there would let it interpolate across the step instead.
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    measured(monkeypatch, {dvd_made.name: (0.0, 0.9999975), dv_made.name: (0.0, 1.0)})
    blink = {'extraction_revision': 'fixed-target-preroll-v2', 'saved_by': 'blink_compare.sh'}
    sparse(sidecar, dvd, dv, 0.0, [(100.0, 0.0, blink), (4000.0, 0.1, blink)])
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dvd_made), str(dv_made))
    copy = json.loads((session / 'alignment.json').read_text())
    first, second = copy['offset_points']                                  # nothing added
    middle = (first['secs'] + second['secs']) / 2
    assert abs(middle - 2050.0 / 0.9999975) < 1e-5                        # the step where it was, moved
    assert player_model(copy, 1500.0) == first['offset'] and player_model(copy, middle - 0.01) == first['offset']
    assert player_model(copy, middle + 0.01) == second['offset']
    notice = ("  [NOTICE] The two files' clocks run 2.5 ppm apart, which a player does not follow where it "
              "holds this alignment's offset flat: up to 4.9 ms, 1950 s from the nearest point. A blink there adds one.")
    assert said[-1] == notice
    # Every start says so, from the session's points as they are, as each
    # player keeps them: dv_annotate.sh does not keep a dual_compare.sh save,
    # and still holds 1950 s flat; a blink between the two, both keep.
    assert m.prepare(str(session), str(dvd_made), str(dv_made)) == \
        [f"  Alignment: this session's copy, derived from {sidecar}", notice]
    copy['offset_points'].insert(1, {'secs': 2050.0, 'offset': 0.04, 'saved_by': 'dual_compare.sh 1.0.0 mpv-nudge'})
    (session / 'alignment.json').write_text(json.dumps(copy))
    assert m.prepare(str(session), str(dvd_made), str(dv_made))[1] == notice
    copy['offset_points'][1].update(blink)
    (session / 'alignment.json').write_text(json.dumps(copy))
    assert m.prepare(str(session), str(dvd_made), str(dv_made))[1] == notice.replace(
        'up to 4.9 ms, 1950 s', 'up to 2.5 ms, 1000 s')


def test_points_a_player_discards_neither_count_nor_change(tmp_path, monkeypatch):
    # dual_compare.sh keeps the one point with a saved_by and holds it flat;
    # dv_annotate.sh keeps none of its kind, so it models all three. No point
    # added could serve one without changing the other: the drift is said.
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    measured(monkeypatch, {dvd_made.name: (0.0, 0.9999975), dv_made.name: (0.0, 1.0)})
    sparse(sidecar, dvd, dv, -1.25, [(100.0, -1.25, {'saved_by': 'blink_compare.sh'}), (2000.0, -1.4, {}),
                                     (4000.0, -1.5, {})])
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dvd_made), str(dv_made))
    copy = json.loads((session / 'alignment.json').read_text())
    assert len(copy['offset_points']) == 3
    assert said[-1].startswith("  [NOTICE] The two files' clocks run 2.5 ppm apart") \
        and 'up to 12.2 ms, 4900 s from the nearest point' in said[-1]


def test_files_made_from_one_source_are_aligned_by_where_each_sits_on_it(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    ai = tmp_path / 'dvd' / 'enhanced' / 'ai' / 'tape_trimmed_20261004' / 'videos' / 'tape_trimmed_mask8_x2plus.mp4'
    ai.parent.mkdir(parents=True)
    ai.write_bytes(b'a' * 900)
    (ai.parent.parent / 'run.json').write_text(json.dumps({'sources': [str(dvd)]}))
    measured(monkeypatch, {dvd_made.name: (0.07, 1.0), ai.name: (0.07, 0.999999)})
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dvd), str(dvd_made))                # the transfer and its encode
    assert said[0] == '  Alignment: derived from where each sits on tape_trimmed.mpg, which both show'
    copy = json.loads((session / 'alignment.json').read_text())
    assert [(p['secs'], p['offset']) for p in copy['offset_points']] == [(0.0, 0.07), (2500.0, 0.07),
                                                                          (5000.0, 0.07)]
    assert (copy['offset'], copy['aligned_at_secs']) == (0.07, 0.0)
    session2 = tmp_path / 'session2'
    session2.mkdir()
    m.prepare(str(session2), str(ai), str(dvd_made))                        # two encodes of it
    copy = json.loads((session2 / 'alignment.json').read_text())
    assert [p['offset'] for p in copy['offset_points']] == [0.0, 0.0025, 0.005]          # its clock 1 ppm slow
    assert copy['offset_points'][0]['saved_by'] == 'alignment_sidecar.py 1.0.0, both made from tape_trimmed.mpg'
    assert json.loads((session2 / m.SOURCE).read_text())['sidecar'] is None


def test_without_a_sidecar_or_a_match_nothing_is_derived(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    calls = measured(monkeypatch, {})
    session = tmp_path / 'session'
    session.mkdir()
    said = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert len(said) == 1 and 'matched tape.dv at 0 of 7 places; nothing is copied' in said[0]
    assert not (session / 'alignment.json').exists()
    sidecar.unlink()
    said = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert said == ['  [NOTICE] These were made from tape.dv and tape_trimmed.mpg, and no sidecar describes '
                    'those two; nothing is copied into the session.']
    assert len(calls) == 1                                                  # nothing measured without a sidecar
    assert m.prepare(str(session), str(dv), str(dvd)) == []                 # neither made from another


def test_without_numpy_a_copy_is_not_aligned_and_the_session_goes_on(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    monkeypatch.setitem(sys.modules, 'numpy', None)                       # import numpy raises ImportError
    monkeypatch.setattr(m.derivative_timeline.shutil, 'which', lambda name: f'/usr/bin/{name}')
    session = tmp_path / 'session'
    session.mkdir()
    result = m.prepare(str(session), str(dv_made), str(dvd_made))
    assert result == ['  [NOTICE] NumPy (python3-numpy) is not installed, so where a copy sits on its source '
                      'cannot be measured; nothing is copied into the session.']
    assert not (session / 'alignment.json').exists()


def test_inputs_exchanged_keep_their_measurements(tmp_path, monkeypatch):
    dvd, dv, sidecar, dvd_made, dv_made = derivatives(tmp_path)
    calls = measured(monkeypatch, {dvd_made.name: (0.07, 1.0), dv_made.name: (-0.0334, 0.9999975)})
    session = tmp_path / 'session'
    session.mkdir()
    m.prepare(str(session), str(dv_made), str(dvd_made))
    said = m.prepare(str(session), str(dvd_made), str(dv_made))           # the other way round, as dual_compare exchanges
    assert said[0] == f'  Alignment: derived from {sidecar} (3 point(s))'
    copy = json.loads((session / 'alignment.json').read_text())
    assert copy['left_file'] == str(dvd_made)
    assert copy['offset_points'][0]['secs'] == 99.93                        # DVD 100.0 on the DVD encode
    assert len(calls) == 2
