"""Unit tests for chapter text conversion.

parse_raw_chapters is pure, so it can be tested directly rather than through a
subprocess. These assert the documented behaviour: "Title mm:ss" lines become
OGM entries, hours are optional, and a title split across lines is rejoined.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


def load(relative: str):
    path = ROOT / relative
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="module")
def converter():
    return load("chapters/libexec/convert.py")


def test_simple_entries(converter):
    out = converter.parse_raw_chapters("Opening 0:00\nSecond 1:30\n")
    assert "CHAPTER01=00:00:00.000" in out
    assert "CHAPTER01NAME=Opening" in out
    assert "CHAPTER02=00:01:30.000" in out
    assert "CHAPTER02NAME=Second" in out


def test_hours_are_supported(converter):
    out = converter.parse_raw_chapters("Late 1:02:03\n")
    assert "CHAPTER01=01:02:03.000" in out


def test_unicode_and_delimiters_are_preserved(converter):
    title = "Café | 東京 = α:β / Привет"
    out = converter.parse_raw_chapters(f"{title} 0:00\n")
    assert f"CHAPTER01NAME={title}" in out


def test_split_line_title_is_supported(converter):
    out = converter.parse_raw_chapters("A title on its own line\n1:02:03\n")
    assert "CHAPTER01=01:02:03.000" in out
    assert "CHAPTER01NAME=A title on its own line" in out


@pytest.mark.parametrize(
    ("content", "message"),
    [
        ("0:00\n", "empty title"),
        ("Bad minutes 60:00\n", "Invalid chapter timestamp"),
        ("Bad seconds 0:60\n", "Invalid chapter timestamp"),
        ("One 0:00\nDuplicate 0:00\n", "duplicates"),
        ("Later 0:10\nEarlier 0:05\n", "precedes"),
    ],
)
def test_ambiguous_or_invalid_entries_are_rejected(converter, content, message):
    with pytest.raises(ValueError, match=message):
        converter.parse_raw_chapters(content)


def test_blank_input_produces_no_chapters(converter):
    assert converter.parse_raw_chapters("\n\n").strip() == ""
