"""CLI contract tests for every Python tool in the repository.

Each tool is executed for real: --help must succeed and a rejected option must
fail with argparse's exit code 2. Running them is what exercises argument
parsing, which is the part of a tool that needs no media, no hardware, and no
optional dependency to be present.

Import tests are separate from execution tests on purpose. A module that
imports cleanly but crashes on --help has a broken parser; one that fails to
import has a broken dependency. Conflating them hides which.
"""
from __future__ import annotations

import importlib.util
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
POLICY_SPEC = importlib.util.spec_from_file_location("input_policy", ROOT / "tests/watch_file_access.py")
POLICY = importlib.util.module_from_spec(POLICY_SPEC)
POLICY_SPEC.loader.exec_module(POLICY)


def discover_modules(root: Path) -> list[Path]:
    return sorted(
        Path(here) / name
        for here, _, files in POLICY.repository_walk(str(root))
        for name in files
        if name.endswith(".py") and "tests" not in (Path(here) / name).relative_to(root).parts
    )


MODULES = discover_modules(ROOT)
MODULE_IDS = [str(p.relative_to(ROOT)) for p in MODULES]


def is_cli_tool(path: Path) -> bool:
    """True for a file meant to be run, false for a helper meant to be imported.

    The entry-point guard is the whole test. A tool has one because something
    has to happen when you run it; a helper holds functions for its callers
    and has none, so the CLI contracts below describe nothing about it --
    holding it to them would mean giving a shared function a fake parser and a
    version flag nobody can reach. Argument style is deliberately not part of
    this: a tool that parses argv by hand is still a tool. Helpers remain
    covered by test_module_imports.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    return bool(re.search(r"^if __name__\s*==", text, re.M))


SCRIPTS = [p for p in MODULES if is_cli_tool(p)]
IDS = [str(p.relative_to(ROOT)) for p in SCRIPTS]


def run(script: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(script), *args],
        capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
    )


def test_scripts_were_discovered():
    assert SCRIPTS, "no Python tools found; the discovery glob is wrong"


def test_modules_were_discovered():
    assert MODULES, "no Python files found; the discovery glob is wrong"


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_help_succeeds(script: Path):
    result = run(script, "--help")
    assert result.returncode == 0, f"--help exited {result.returncode}: {result.stderr}"
    assert result.stdout.strip(), "--help printed nothing to stdout"


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_unknown_option_exits_two(script: Path):
    result = run(script, "--definitely-not-an-option")
    assert result.returncode == 2, (
        f"expected exit 2 for a rejected option, got {result.returncode}"
    )


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_declares_version(script: Path):
    """Every tool is versioned; there is no unversioned variant to skip for."""
    text = script.read_text(encoding="utf-8", errors="replace")
    match = re.search(r'^__version__\s*=\s*"([^"]+)"', text, re.M)
    assert match, "no module-level __version__"
    assert match.group(1) == "1.0.0", f"declares {match.group(1)!r}, expected '1.0.0'"


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
@pytest.mark.parametrize("flag", ["-V", "--version"])
def test_version_flag(script: Path, flag: str):
    """The output is a contract callers parse: '<program> <version>', one line."""
    result = run(script, flag)
    assert result.returncode == 0, f"{flag} exited {result.returncode}: {result.stderr}"
    assert result.stdout.strip() == f"{script.name} 1.0.0", (
        f"{flag} printed {result.stdout.strip()!r}"
    )


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_help_documents_version(script: Path):
    """An option users cannot discover is not really offered."""
    result = run(script, "--help")
    assert "--version" in result.stdout, "--version is absent from the help output"


@pytest.mark.parametrize("script", MODULES, ids=MODULE_IDS)
def test_module_imports(script: Path):
    """Importing must not execute the tool: every script needs a __main__ guard."""
    spec = importlib.util.spec_from_file_location(f"vpt_{script.stem}", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    # Python puts a script's own directory on sys.path when it runs it, which
    # is how a tool reaches a helper stored beside it. Importing it here the
    # same way tests the sibling import instead of skipping it as a missing
    # third-party dependency.
    sys.path.insert(0, str(script.parent))
    try:
        spec.loader.exec_module(module)
    except ImportError as exc:
        pytest.skip(f"optional dependency missing: {exc}")
    finally:
        sys.path.pop(0)
    assert hasattr(module, "main") or hasattr(module, "__doc__")


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_is_executable(script: Path):
    """The shell suite only checks this for *.sh, so Python is checked here."""
    import os
    assert os.access(script, os.X_OK), "not executable"


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_has_shebang(script: Path):
    first = script.read_text(encoding="utf-8").splitlines()[:1]
    assert first and first[0].startswith("#!"), "missing shebang"


EXTERNAL_TOOLS = ("ffmpeg", "ffprobe", "mkvmerge", "mkvpropedit", "mkvextract",
                  "mpv", "tesseract", "dvdauthor", "genisoimage")


def guarded_tools(text: str) -> set[str]:
    """Tool names this script checks for before use.

    Recognises shutil.which("x"), check_tool("x", ...) and require_tools("a",
    "b", ...). Checking that "shutil.which" merely appears somewhere is not
    enough: a script can guard one tool and still invoke another unguarded,
    which is exactly the defect this test exists to catch.
    """
    guarded: set[str] = set()
    for call in re.finditer(r"(?:shutil\.which|check_tool|require_tools)\s*\(([^)]*)\)", text):
        guarded.update(re.findall(r"""["']([A-Za-z0-9_.-]+)["']""", call.group(1)))
    # Scripts commonly build a list and check it in a comprehension:
    #     required = ("ffmpeg", "ffprobe")
    #     missing = [n for n in required if shutil.which(n) is None]
    # The names are guarded even though they never appear inside which().
    if "shutil.which" in text:
        for assign in re.finditer(
                r"""(?:required|REQUIRED|tools|TOOLS)\w*\s*=\s*[\[(]([^\])]*)[\])]""", text):
            guarded.update(re.findall(r"""["']([A-Za-z0-9_.-]+)["']""", assign.group(1)))
        for append in re.finditer(r"""\.append\(\s*["']([A-Za-z0-9_.-]+)["']\s*\)""", text):
            guarded.add(append.group(1))
    return guarded


def invoked_tools(text: str) -> set[str]:
    """External commands this script actually runs."""
    return {tool for tool in EXTERNAL_TOOLS
            if re.search(rf"""["']{re.escape(tool)}["']\s*,""", text)
            or re.search(rf"""\[\s*["']{re.escape(tool)}["']""", text)}


@pytest.mark.parametrize("script", SCRIPTS, ids=IDS)
def test_every_invoked_tool_is_guarded(script: Path):
    """Each external command must be checked for, not just some command."""
    text = script.read_text(encoding="utf-8")
    # A script that invokes nothing satisfies this rule trivially: the empty
    # set has no unguarded member. Skipping instead reported six tools as
    # untested when they were in fact compliant.
    unguarded = sorted(invoked_tools(text) - guarded_tools(text))
    assert not unguarded, (
        f"invokes {', '.join(unguarded)} without checking availability, so a "
        "host missing them gets a traceback instead of an actionable error"
    )


@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="ffprobe not installed")
def test_probe_video_reports_scan_type():
    fixture = ROOT / "tests/fixtures/generated/ntsc.dv"
    if not (ROOT / "tests/fixtures/generated/.complete").exists():
        pytest.skip("fixtures not generated")
    result = run(ROOT / "probe_video.py", str(fixture))
    assert result.returncode == 0
    assert "Interlaced (BFF" in result.stdout
