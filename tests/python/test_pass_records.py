"""Cache selection stays sensitive to code, not incidental directory layout."""
import importlib.util
import os
import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]
LIBRARY = ROOT / "tests/lib/pass_records.sh"
WATCHER = ROOT / "tests/watch_file_access.py"
IGNORED_FOLDERS = [
    ".git", ".pytest_cache", ".ruff_cache", ".mypy_cache", ".local-state",
    ".venv", "venv", "node_modules", "__pycache__", ".cache.py",
    "tests/fixtures/generated", "tests/coverage-shell", "tests/coverage-html",
    "tests/local", "tests/work", "tests/tmp", "tests/output", "tests/results",
    "tests/artifacts",
]


def cache_check(root, cache, command, extra_env=None):
    env = dict(os.environ, VPT_TEST_CACHE_DIR=str(cache), **(extra_env or {}))
    result = subprocess.run(
        ["bash", "-c", 'source "$1"; PR_ROOT=$2; PR_FILE="$PR_DIR/passes.tsv"; ' + command,
         "test", str(LIBRARY), str(root)],
        env=env, capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


@pytest.fixture
def recorded_tree(tmp_path):
    root, cache = tmp_path / "tree", tmp_path / "cache"
    root.mkdir()
    (root / "tests/fixtures").mkdir(parents=True)
    (root / "tool.py").write_text("print('original')\n")
    cache_check(root, cache, 'pr_record sample "" "" ./ tests/ tests/fixtures/ tool.py')
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    return root, cache


@pytest.mark.parametrize("name", IGNORED_FOLDERS)
def test_metadata_directory_creation_and_removal_keeps_a_pass(recorded_tree, name):
    root, cache = recorded_tree
    directory = root / name
    directory.mkdir(parents=True)
    (directory / "cached.py").write_text("cache contents\n")
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    cache_check(root, cache, 'pr_record sample "" "" ./ tests/ tests/fixtures/ tool.py')
    shutil.rmtree(directory)
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"


@pytest.mark.parametrize("name", ["new.py", "new.sh", ".helper.py", "new_package"])
def test_new_code_invalidates_a_pass(recorded_tree, name):
    root, cache = recorded_tree
    path = root / name
    if path.suffix:
        path.write_text("new code\n")
    else:
        path.mkdir()
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"
    cache_check(root, cache, 'pr_record sample "" "" ./ tool.py')
    if path.is_dir():
        path.rmdir()
    else:
        path.unlink()
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"


def test_a_log_does_not_invalidate_a_pass_but_a_source_edit_does(recorded_tree):
    root, cache = recorded_tree
    (root / "run.log").write_text("test output\n")
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    (root / "tool.py").write_text("print('changed')\n")
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"


def test_a_file_recorded_explicitly_still_counts(recorded_tree):
    root, cache = recorded_tree
    (root / "settings").mkdir()
    source = root / "settings/config.txt"
    source.write_text("original\n")
    cache_check(root, cache, 'pr_record sample "" "" ./ tool.py settings/config.txt')
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    source.write_text("changed\n")
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"


def test_a_staged_copy_and_working_tree_share_a_pass(recorded_tree, tmp_path):
    root, cache = recorded_tree
    copied = tmp_path / "staged-copy"
    shutil.copytree(root, copied)
    (copied / ".ruff_cache").mkdir()
    assert cache_check(copied, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"


def test_recursive_cli_discovery_prunes_all_excluded_folders(recorded_tree):
    root, _ = recorded_tree
    spec = importlib.util.spec_from_file_location("cli_contract", ROOT / "tests/python/test_cli_contract.py")
    cli = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(cli)
    (root / "package").mkdir()
    (root / "package/nested.py").write_text("pass\n")
    (root / ".helper.py").write_text("pass\n")
    for name in IGNORED_FOLDERS:
        directory = root / name
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "not_a_tool.py").write_text("this is not repository code\n")
    assert [str(p.relative_to(root)) for p in cli.discover_modules(root)] == [
        ".helper.py", "package/nested.py", "tool.py",
    ]
    (root / "package/new.py").write_text("pass\n")
    assert root / "package/new.py" in cli.discover_modules(root)


def test_the_python_import_scan_also_prunes_excluded_folders(recorded_tree):
    root, cache = recorded_tree
    before = cache_check(root, cache, "pr_python_lines")
    for name in IGNORED_FOLDERS:
        directory = root / name
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "not_a_tool.py").write_text("import nonexistent_test_dependency\n")
    assert cache_check(root, cache, "pr_python_lines") == before


@pytest.fixture
def fake_site(recorded_tree, tmp_path):
    """A tree importing fakemod, and a site folder whose fakemod-dist requires:
    helper with its extra "feature" (whose own requirements include one for
    that extra and one for another), a package only a platform that does not
    exist installs, and one this Python always installs. An optional extra of
    fakemod-dist nobody asks for, and a package nothing requires, are there too."""
    root, cache = recorded_tree
    (root / "uses.py").write_text("import fakemod\n")
    site = tmp_path / "site"
    (site / "fakemod").mkdir(parents=True)
    (site / "fakemod/__init__.py").write_text("")

    def dist(name, version, *requires, top=None):
        info = site / f"{name.replace('-', '_')}-1.0.dist-info"     # as pip names it
        info.mkdir(exist_ok=True)
        (info / "METADATA").write_text(f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n"
                                       + "".join(f"Requires-Dist: {r}\n" for r in requires))
        if top:
            (info / "top_level.txt").write_text(top + "\n")

    dist("fakemod-dist", "1.0", "helper[feature]", 'fakeextra ; extra == "x"',
         'windep ; sys_platform == "no-such-platform"', 'pydep ; python_version >= "3"', top="fakemod")
    dist("helper", "1.0", 'featdep ; extra == "feature"', 'otherdep ; extra == "other"')
    for name in ("featdep", "otherdep", "fakeextra", "windep", "pydep", "unrelated"):
        dist(name, "1.0")

    def packages(*path):
        env = {"PYTHONPATH": os.pathsep.join([*map(str, path), str(site)])}
        lines = cache_check(root, cache, "pr_python_lines", env).splitlines()
        assert any(line.startswith("module\tfakemod\tfakemod-dist==") for line in lines), lines
        return [line for line in lines if line.startswith("packages\t")]

    return dist, packages


@pytest.mark.parametrize("name, counts", [
    ("unrelated", False),     # nothing imports or requires it: a system tool's package, say
    ("fakeextra", False),     # an optional extra of fakemod-dist that nothing asks for
    ("otherdep", False),      # an extra of helper other than the one asked for
    ("windep", False),        # only a platform this is not installs it
    ("helper", True),         # required by the package of an imported module
    ("featdep", True),        # required by helper's extra that fakemod-dist asks for
    ("pydep", True),          # its marker holds on this Python
])
def test_the_package_signature_covers_what_the_checks_can_load(fake_site, name, counts):
    dist, packages = fake_site
    before = packages()
    dist(name, "2.0")
    assert (packages() != before) == counts


def test_without_the_packaging_library_every_requirement_counts(fake_site, tmp_path):
    """Markers cannot be read, so a requirement they would rule out counts:
    an upgrade reruns more than it needs to, never less."""
    dist, packages = fake_site
    blocked = tmp_path / "blocked"
    (blocked / "packaging").mkdir(parents=True)
    (blocked / "packaging/__init__.py").write_text("raise ImportError('not here')\n")
    for name in ("windep", "otherdep", "featdep"):
        before = packages(blocked)
        dist(name, "2.0")
        assert packages(blocked) != before, name


def test_watched_reads_ignore_cache_and_generated_folders(recorded_tree):
    root, cache = recorded_tree
    shutil.copy2(WATCHER, root / "tests/watch_file_access.py")
    for name in IGNORED_FOLDERS:
        directory = root / name
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "cached.py").write_text("not repository code\n")
    (root / ".ruff_cache/0.12.4").mkdir()
    observed = cache_check(root, cache, '''
pr_start passes.tsv "$PR_ROOT" "$PR_DIR/marks"
trap pr_stop EXIT
$PR_RECORDING || { echo "the watcher did not start: it needs python3 and inotify" >&2; exit 1; }
pr_begin
python3 - "$PR_ROOT" <<'PY'
import os, pathlib, sys
for here, _, files in os.walk(sys.argv[1]):
    for name in files:
        pathlib.Path(here, name).read_bytes()
PY
opened=$(pr_opened) || { echo "the watcher dropped events or stopped answering" >&2; exit 1; }
mapfile -t paths <<<"$opened"
printf '%s\n' "${paths[@]}"
pr_record sample "" "" "${paths[@]}"
pr_unchanged sample "" || exit 1
''').splitlines()
    assert "./" in observed and "tool.py" in observed and "tests/" in observed
    assert all(not (p.rstrip("/") == name or p.startswith(name + "/"))
               for p in observed for name in IGNORED_FOLDERS)
    shutil.rmtree(root / ".ruff_cache")
    (root / ".ruff_cache/0.13.0").mkdir(parents=True)
    (root / ".ruff_cache/0.13.0/cached.py").write_text("different cache\n")
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    for name in IGNORED_FOLDERS:
        shutil.rmtree(root / name)
    assert cache_check(root, cache, 'pr_unchanged sample "" && echo unchanged') == "unchanged"
    (root / "tool.py").write_text("changed repository code\n")
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"


def test_watched_bytecode_reads_are_recorded_as_source(recorded_tree):
    root, cache = recorded_tree
    shutil.copy2(WATCHER, root / "tests/watch_file_access.py")
    (root / "__pycache__").mkdir()
    (root / "__pycache__/tool.cpython-310.pyc").write_bytes(b"cached bytecode")
    observed = cache_check(root, cache, '''
pr_start passes.tsv "$PR_ROOT" "$PR_DIR/marks"
trap pr_stop EXIT
$PR_RECORDING || { echo "the watcher did not start: it needs python3 and inotify" >&2; exit 1; }
pr_begin
python3 - "$PR_ROOT" <<'PY'
import pathlib, sys
pathlib.Path(sys.argv[1], '__pycache__/tool.cpython-310.pyc').read_bytes()
PY
opened=$(pr_opened) || { echo "the watcher dropped events or stopped answering" >&2; exit 1; }
mapfile -t paths <<<"$opened"
printf '%s\n' "${paths[@]}"
pr_record sample "" "" "${paths[@]}"
''').splitlines()
    assert "tool.py" in observed
    assert all("__pycache__" not in p for p in observed)
    (root / "tool.py").write_text("changed repository code\n")
    assert cache_check(root, cache, 'if pr_unchanged sample ""; then echo unchanged; else echo changed; fi') == "changed"
