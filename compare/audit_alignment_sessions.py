#!/usr/bin/env python3
"""Audit saved blink-comparison alignment sessions without modifying them.

Use this after a batch alignment run, before translating chapters, after moving
media, or after changing alignment/extraction logic. It checks provenance,
input fingerprints, calibration spacing, conflicting nearby points, outstanding
visual spot-checks, chapter-seed snapshots, and optional required checkpoints.

Requirements JSON schema::

  {"sessions": [{"name": "compare_left_vs_right",
                  "span": [0, 3600], "checkpoints": [30, 1800, 3570]}]}

``name`` is the session directory basename. ``span`` is reported for context;
``checkpoints`` are seconds on the RIGHT timeline. A saved point's RIGHT time is
``secs - offset``. Missing checkpoints are errors.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

__version__ = "1.0.0"
DEFAULT_REVISION = "fixed-target-preroll-v2"
DEFAULT_SAVED_BY_SUFFIX = "resume-left-v4-fixed-target-preroll"


def load_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read JSON {path}: {error}") from error


def requirements(path: Path | None):
    if path is None:
        return {}
    data = load_json(path)
    rows = data.get("sessions")
    if not isinstance(rows, list):
        raise ValueError("requirements JSON must contain a sessions array")
    result = {}
    for row in rows:
        if not isinstance(row, dict) or not row.get("name"):
            raise ValueError("every requirements session needs a name")
        if row["name"] in result:
            raise ValueError(f"duplicate required session: {row['name']}")
        result[row["name"]] = row
    return result


def risky(point):
    return (point.get("recovery_confidence") == "spot-check"
            and abs(int(point.get("recovery_nudge_frames", 0))) >= 2
            and float(point.get("recovery_anchor_agreement", 1.0)) < 0.3)


def accepted(point, args):
    return (point.get("extraction_revision") == args.accepted_revision
            or (args.accepted_saved_by_suffix
                and str(point.get("saved_by", "")).endswith(
                    args.accepted_saved_by_suffix)))


def selected_points(data, args):
    points = data.get("offset_points") or []
    current = [point for point in points if accepted(point, args)]
    return current or points


def audit_session(path: Path, requirement, args):
    result = {"name": path.parent.name, "alignment": str(path),
              "errors": [], "warnings": []}
    try:
        data = load_json(path)
    except ValueError as error:
        result["errors"].append(str(error))
        return result

    for role in ("left_file", "right_file"):
        value = data.get(role)
        if not value:
            result["errors"].append(f"missing {role}")
            continue
        media = Path(value)
        if not media.is_file():
            result["errors"].append(f"{role} not found: {media}")
            continue
        expected = data.get(role + "_size")
        if expected is not None and media.stat().st_size != int(expected):
            result["errors"].append(
                f"{role} size changed: saved {expected}, current {media.stat().st_size}")

    raw = data.get("offset_points") or []
    points = selected_points(data, args)
    if not points:
        result["errors"].append("no offset_points")
        return result
    current = sum(accepted(point, args) for point in raw)
    result.update(point_count=len(points), raw_point_count=len(raw),
                  accepted_revision_points=current)
    if current and current != len(raw):
        result["warnings"].append(
            f"mixed revisions: {current}/{len(raw)} use {args.accepted_revision}")
    if not current:
        result["warnings"].append(
            f"no points use accepted revision {args.accepted_revision}; auditing raw fallback")

    try:
        timeline = sorted((float(p["secs"]) - float(p["offset"]),
                           float(p["offset"]), p) for p in points)
    except (KeyError, TypeError, ValueError) as error:
        result["errors"].append(f"invalid point: {error}")
        return result
    gaps = [b[0] - a[0] for a, b in zip(timeline, timeline[1:])]
    result["right_timeline_secs"] = [round(row[0], 6) for row in timeline]
    result["max_gap_secs"] = round(max(gaps, default=0.0), 6)
    if gaps and max(gaps) > args.max_gap:
        result["warnings"].append(
            f"maximum calibration gap {max(gaps):.3f}s exceeds {args.max_gap:.3f}s")

    conflicts = []
    for left, right in zip(timeline, timeline[1:]):
        if (right[0] - left[0] <= args.nearby
                and abs(right[1] - left[1]) > args.frame_period):
            conflicts.append({"right_secs": [left[0], right[0]],
                              "offsets": [left[1], right[1]]})
    result["nearby_conflicts"] = conflicts
    if conflicts:
        result["warnings"].append(
            f"{len(conflicts)} nearby point pair(s) differ by more than one frame")
    pending = []
    for _, _, point in timeline:
        try:
            if risky(point):
                pending.append(point)
        except (TypeError, ValueError) as error:
            result["errors"].append(f"invalid recovery metadata: {error}")
    result["pending_spot_checks"] = len(pending)
    if pending:
        result["errors"].append(f"{len(pending)} recovery spot-check(s) remain")

    if requirement:
        result["required_span"] = requirement.get("span")
        checkpoints = [float(value) for value in requirement.get("checkpoints", [])]
        missing = [value for value in checkpoints
                   if not any(abs(row[0] - value) <= args.tolerance for row in timeline)]
        result["required_checkpoints"] = checkpoints
        result["missing_checkpoints"] = missing
        if missing:
            result["errors"].append(f"{len(missing)} required checkpoint(s) missing")

    left = data.get("left_file")
    if left:
        media = Path(left)
        record = media.with_suffix("").with_name(media.stem + ".annotations") / "chapter_seed_record.json"
        result["chapter_seed_record"] = str(record)
        if record.is_file():
            try:
                seed = load_json(record)
                result["chapter_seed_matches"] = seed.get("alignment_points") == raw
                if not result["chapter_seed_matches"]:
                    result["warnings"].append("chapter seed uses a different alignment snapshot")
            except ValueError as error:
                result["warnings"].append(str(error))
        else:
            result["chapter_seed_matches"] = None
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sessions", type=Path,
                        help="directory containing compare_*/alignment.json")
    parser.add_argument("--requirements", type=Path,
                        help="optional required-session/checkpoint JSON")
    parser.add_argument("--json", type=Path, dest="json_output",
                        help="also write the complete report as JSON")
    parser.add_argument("--accepted-revision", default=DEFAULT_REVISION)
    parser.add_argument("--accepted-saved-by-suffix",
                        default=DEFAULT_SAVED_BY_SUFFIX,
                        help="also accept saved_by values ending in this text")
    parser.add_argument("--tolerance", type=float, default=10.0,
                        help="required-checkpoint tolerance in seconds (default: 10)")
    parser.add_argument("--max-gap", type=float, default=1800.0,
                        help="warn above this calibration gap in seconds (default: 1800)")
    parser.add_argument("--nearby", type=float, default=60.0,
                        help="nearby-point conflict window in seconds (default: 60)")
    parser.add_argument("--frame-period", type=float, default=1001 / 30000,
                        help="offset disagreement considered one frame")
    parser.add_argument("--strict", action="store_true",
                        help="return failure for warnings as well as errors")
    parser.add_argument("-V", "--version", action="version",
                        version=f"%(prog)s {__version__}")
    args = parser.parse_args()
    if not args.sessions.is_dir():
        parser.error(f"sessions directory not found: {args.sessions}")
    try:
        required = requirements(args.requirements)
    except ValueError as error:
        parser.error(str(error))
    paths = sorted(args.sessions.glob("compare_*/alignment.json"))
    if not paths and not required:
        parser.error(
            f"no alignment sessions found in {args.sessions}; expected "
            "compare_*/alignment.json directly below this directory. "
            "For dual_compare.sh, check the preservation root's comparisons/ "
            "directory or the location selected with --compare-dir")
    found = {path.parent.name for path in paths}
    results = [audit_session(path, required.get(path.parent.name), args)
               for path in paths]
    for name in sorted(set(required) - found):
        results.append({"name": name, "alignment": None,
                        "errors": ["required session is missing"], "warnings": []})
    report = {"sessions_root": str(args.sessions), "sessions": results,
              "totals": {"sessions": len(results),
                         "errors": sum(len(row["errors"]) for row in results),
                         "warnings": sum(len(row["warnings"]) for row in results)}}
    for row in results:
        state = "ERROR" if row["errors"] else "WARN" if row["warnings"] else "OK"
        print(f"{state:5} {row['name']}: points={row.get('point_count', 0)} "
              f"max_gap={row.get('max_gap_secs', 0):.3f}s")
        for message in row["errors"] + row["warnings"]:
            print(f"      {message}")
    print("Summary: {sessions} session(s), {errors} error(s), {warnings} warning(s)".
          format(**report["totals"]))
    if args.json_output:
        args.json_output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    raise SystemExit(1 if report["totals"]["errors"] or
                     (args.strict and report["totals"]["warnings"]) else 0)


if __name__ == "__main__":
    main()
