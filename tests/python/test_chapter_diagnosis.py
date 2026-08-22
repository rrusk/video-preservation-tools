"""The alignment diagnosis must not mistake a few outliers for a trend.

A drift verdict recommends `retime_chapters.py --snap`, which moves every mark
in the set. Reaching that verdict because a candidate cluster happens to span a
few frames -- while most marks sit exactly on their cut -- would repair a
handful of wrong marks by moving all the correct ones. Each scenario below is a
shape the measurements can take, and the verdict each must produce.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "check_chapter_alignment", ROOT / "chapters" / "check_chapter_alignment.py")
CCA = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CCA)


def results(deltas, spacing=100.0):
    """Measurements with one candidate per mark, evenly spaced in time."""
    out = []
    for i, delta in enumerate(deltas, 1):
        status = "on-cut" if abs(delta) <= CCA.DEFAULT_TOLERANCE else "off-cut"
        out.append(dict(n=i, mark=i * spacing, title=f"ch{i}", cut=i * spacing + delta,
                        delta=delta, status=status, candidates=[delta]))
    return out


def test_mostly_zero_with_outliers_is_not_drift():
    """The case that motivated this: 13 of 18 already on their cut.

    The wording matters as much as the verdict. A mark that does not coincide
    with a cut may be labelling a subsection of continuous footage, so the
    report must not present it as a defect awaiting correction.
    """
    deltas = [0.0] * 13 + [2.0, -1.0, 2.0, 0.0, 1.5]
    verdict = CCA.diagnose(results(deltas))
    assert "no systematic timing error" in verdict, verdict
    assert "--snap" not in verdict, "must not recommend moving every mark"
    assert "correct with --set" not in verdict, \
        "non-cut placements must not be presented as requiring correction"


def test_genuine_linear_drift_is_drift():
    deltas = [round(-6.0 * i / 19, 1) for i in range(20)]
    verdict = CCA.diagnose(results(deltas))
    assert "drift" in verdict and "--snap" in verdict, verdict


def test_monotonic_stepwise_displacement_is_drift():
    """Whole-frame steps, as frames missing from the media produce."""
    deltas = [0, 0, 0, -1, -1, -2, -2, -3, -3, -5, -5, -6, -6, -7, -8, -9, -10]
    verdict = CCA.diagnose(results([float(d) for d in deltas]))
    assert "drift" in verdict and "--snap" in verdict, verdict


def test_uniform_displacement_is_a_shift():
    deltas = [-8.0, -8.0, -8.1, -7.9, -8.0, -8.0, -8.1, -8.0]
    verdict = CCA.diagnose(results(deltas))
    assert "uniform shift" in verdict, verdict
    assert "--shift 8" in verdict, verdict


def test_mixed_unrelated_offsets_give_no_single_model():
    deltas = [0.0, 14.0, 0.0, -22.0, 0.0, 31.0, 0.0, -17.0, 40.0, -35.0]
    verdict = CCA.diagnose(results(deltas))
    assert "--snap" not in verdict, verdict
    assert "no systematic timing error" in verdict, verdict


def test_all_on_cut_is_clean():
    assert CCA.diagnose(results([0.0, 0.1, -0.1, 0.0, 0.2, 0.0])) == \
        "every measurable mark is on its cut"


@pytest.mark.parametrize("deltas", [
    [0.0] * 13 + [2.0, -1.0, 2.0, 0.0, 1.5],
    [0.0, 14.0, 0.0, -22.0, 0.0, 31.0, 0.0, -17.0, 40.0, -35.0],
])
def test_snap_is_never_recommended_without_trend_evidence(deltas):
    assert "--snap" not in CCA.diagnose(results(deltas))
