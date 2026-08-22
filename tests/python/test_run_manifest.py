"""Run lifecycle and portability contracts; no media or real archive access."""
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/run_manifest.py'
spec = importlib.util.spec_from_file_location('run_manifest', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def cli(*args, ok=True):
    result = subprocess.run(['python3', str(TOOL), *map(str, args)], text=True,
                            capture_output=True)
    if ok:
        assert result.returncode == 0, result.stderr
    return result


def make_run(root, name='20260908-120000_test', settings=None):
    run = root / name
    run.mkdir(parents=True)
    cli('init', run, '--class', 'distribution', '--entry-point', 'batch.sh',
        '--preservation-root', root, '--command-json', '["batch.sh", "a b"]')
    cli('set', run, 'settings', json.dumps(settings or {'kind': 'dv'}))
    return run


def test_resume_preserves_outputs_and_start(tmp_path):
    run = make_run(tmp_path)
    cli('append', run, 'videos', '{"path":"videos/day.mp4"}')
    before = m.load(run)
    cli('finish', run)
    cli('init', run, '--class', 'distribution', '--entry-point', 'batch.sh',
        '--preservation-root', tmp_path)
    after = m.load(run)
    assert after['started'] == before['started']
    assert after['videos'] == before['videos']
    assert after['finished'] is None
    assert after['resumptions']


def test_child_cannot_reinitialize_parent(tmp_path):
    run = make_run(tmp_path)
    before = (run / 'run.json').read_bytes()
    result = cli('init', run, '--class', 'distribution', '--entry-point', 'child.sh',
                 '--preservation-root', tmp_path, ok=False)
    assert result.returncode != 0
    assert (run / 'run.json').read_bytes() == before


def test_adoption_skips_corrupt_and_finished_and_matches_settings(tmp_path):
    run = make_run(tmp_path, settings={'kind': 'dv', 'crf': 20, 'input': '/a'})
    newer = make_run(tmp_path, '20260909-120000_finished')
    cli('finish', newer)
    broken = tmp_path / '20260910-120000_broken'
    broken.mkdir()
    (broken / 'run.json').write_text('{')
    result = cli('adoptable', tmp_path, '--class', 'distribution', '--settings',
                 json.dumps({'kind': 'dv', 'crf': 20, 'input': '/a'}))
    assert result.stdout.strip() == str(run)
    result = cli('adoptable', tmp_path, '--class', 'distribution', '--settings',
                 json.dumps({'kind': 'dv', 'crf': 23, 'input': '/a'}), ok=False)
    assert result.returncode == 1


def test_inventory_is_relative_and_append_is_idempotent(tmp_path):
    run = make_run(tmp_path)
    (run / 'artifacts').mkdir()
    (run / 'artifacts/report.txt').write_text('result')
    cli('append', run, 'sources', '"/archive/source.avi"')
    cli('append', run, 'sources', '"/archive/source.avi"')
    cli('finish', run)
    assert m.load(run)['sources'] == ['/archive/source.avi']
    assert m.load(run)['artifacts'] == [{'path': 'artifacts/report.txt'}]
    assert "'a b'" in (run / 'run.md').read_text()


@pytest.mark.parametrize('external', [False, True])
def test_completed_output_mapping_is_readable_and_survives_run_move(tmp_path, external):
    run = make_run(tmp_path)
    source = tmp_path / "capture's original.dv"
    source.write_bytes(b'capture')
    alias = tmp_path / 'alias.dv'
    alias.symlink_to(source)
    output = (tmp_path / 'external' if external else run / 'videos') / 'copy.mp4'
    output.parent.mkdir()
    output.write_bytes(b'verified video')
    path = str(output) if external else 'videos/copy.mp4'
    cli('append', run, 'videos', json.dumps({'path': path, 'detail': 'reviewed copy'}))
    cli('record-output', run, alias, output)
    cli('record-output', run, source, output)
    entry, = m.load(run)['videos']
    assert entry == {'path': path, 'detail': 'reviewed copy', 'source': str(source), 'completed': True}
    assert str(source) in (run / 'run.md').read_text()
    moved = tmp_path / 'moved-run'
    run.rename(moved)
    expected = output if external else moved / 'videos/copy.mp4'
    assert cli('source-output', moved, alias).stdout.strip() == str(expected)
    expected.unlink()
    assert cli('source-output', moved, source, ok=False).returncode == 1


def test_unfinished_or_missing_output_is_not_recorded_as_completed(tmp_path):
    run = make_run(tmp_path)
    source = tmp_path / 'capture.dv'
    output = run / 'empty.mp4'
    output.touch()
    cli('append', run, 'videos', json.dumps({'path': 'empty.mp4', 'source': str(source)}))
    before = (run / 'run.json').read_bytes()
    assert cli('record-output', run, source, output, ok=False).returncode != 0
    assert (run / 'run.json').read_bytes() == before
    assert cli('source-output', run, source, ok=False).returncode == 1


@pytest.mark.parametrize('bad_id', ['..', '.', '../escape', '/absolute', 'two/parts'])
def test_run_ids_cannot_escape_root(bad_id):
    result = subprocess.run(['bash', '-c', 'source "$1"; run_validate_id "$2"',
                             'test', str(ROOT / 'lib/run_lib.sh'), bad_id],
                            capture_output=True)
    assert result.returncode != 0


def recorded_run(root, name, started, **fields):
    run = root / name
    run.mkdir(parents=True)
    data = {'run_id': name, 'class': 'distribution', 'started': started,
            'finished': None, 'settings': {'kind': 'dv'}, 'videos': [], **fields}
    (run / 'run.json').write_text(json.dumps(data))
    return run


@pytest.mark.parametrize('lookup', ['adoptable', 'latest', 'source-logs'])
def test_lookups_use_start_instants_not_names_and_keep_their_filters(tmp_path, lookup):
    source = tmp_path / 'capture.avi'
    run_class = 'capture' if lookup == 'source-logs' else 'distribution'
    fields = {'class': run_class, 'videos': [{'path': str(source)}]}
    older = recorded_run(tmp_path, 'zzz-custom-name', '2026-10-16T19:00:00+02:00', **fields)
    newer = recorded_run(tmp_path, 'aaa-custom-name', '2026-10-16T12:30:00-07:00', **fields)
    # A future run of another class must not win any of these lookups.
    recorded_run(tmp_path, 'foreign', '2026-10-17T00:00:00Z', **{'class': 'other'})
    if lookup == 'adoptable':
        recorded_run(tmp_path, 'finished', '2026-10-18T00:00:00Z', finished='done')
        recorded_run(tmp_path, 'wrong-settings', '2026-10-19T00:00:00Z', settings={'kind': 'avchd'})
        args = ('--class', run_class, '--settings', '{"kind":"dv"}')
        expected = newer
    elif lookup == 'latest':
        # A completed newest run is eligible for auditing and exporting.
        data = m.load(newer)
        data['finished'] = 'done'
        (newer / 'run.json').write_text(json.dumps(data))
        recorded_run(tmp_path, 'wrong-settings', '2026-10-19T00:00:00Z', settings={'kind': 'avchd'})
        args = ('--class', run_class, '--where', 'kind=dv')
        expected = newer
    else:
        for run in (older, newer):
            (run / 'logs').mkdir()
            (run / 'logs/capture.log').write_text(run.name)
        unrelated = dict(fields, videos=[{'path': str(tmp_path / 'other.avi')}])
        recorded_run(tmp_path, 'wrong-source', '2026-10-19T00:00:00Z', **unrelated)
        args = (source,)
        expected = newer / 'logs/capture.log'
    assert cli(lookup, tmp_path, *args).stdout.strip() == str(expected)


@pytest.mark.parametrize('started', [None, 'not a timestamp', '2026-10-16T12:00:00'])
def test_unknown_start_times_are_reported_and_never_used_as_name_fallback(tmp_path, started):
    valid = recorded_run(tmp_path, 'aaa-valid', '2026-10-16T12:00:00Z')
    invalid = recorded_run(tmp_path, '99991231-235959_invalid', started)
    if started is None:
        data = m.load(invalid)
        del data['started']
        (invalid / 'run.json').write_text(json.dumps(data))
    result = cli('latest', tmp_path, '--class', 'distribution')
    assert result.stdout.strip() == str(valid)
    assert str(invalid) in result.stderr and 'started' in result.stderr
    shutil.rmtree(valid)
    result = cli('latest', tmp_path, '--class', 'distribution', ok=False)
    assert result.returncode == 1 and result.stdout == ''


def test_equal_start_instants_have_a_stable_tie_breaker(tmp_path):
    recorded_run(tmp_path, 'a', '2026-10-16T12:00:00Z')
    expected = recorded_run(tmp_path, 'b', '2026-10-16T05:00:00-07:00')
    assert cli('latest', tmp_path).stdout.strip() == str(expected)
