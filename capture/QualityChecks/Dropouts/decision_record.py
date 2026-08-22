#!/usr/bin/env python3
"""Keep a reviewer's decisions on a findings tree, and check a later build
against them.

A review of a findings tree (build_dropout_findings.py) ends in decisions:
for each item, splice, recapture, repair, ignore or misaligned, with a note.
They live in the tree's two plans and its confirmed_defects.tsv, and a
rebuild carries them onto the items it finds again. A full re-judge can
change what an item proposes, or not find it at all, and a decision carried
across hides that. So the decisions are written out once, from the tree they
were made on, to a record of their own, and a later build is compared with
the record: every item whose proposal or verdict is no longer what it was
when it was decided, every decided item the build does not find, and every
new item that proposes something nobody has decided.

    decision_record.py snapshot --root TREE --out RECORD.tsv
    decision_record.py compare --record RECORD.tsv --root TREE [--report FILE]
    decision_record.py restore --record RECORD.tsv --root TREE

`restore` puts a record's decisions into TREE's decision ledger
(review_decisions.tsv), from which the next plans carry each to its event
wherever it has no decision of its own; a decision made since in TREE's
plans is never overridden. `snapshot` only reads TREE. `compare` writes its report (by default
DECISION_CHECK.md in TREE) and prints a summary; it exits 1 when there is
anything to look at, 0 when the build agrees with the record throughout, and
2 when the check could not be made.
"""
from __future__ import annotations

import argparse
import csv
import os
import sys
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_dropout_findings as bf      # noqa: E402

__version__ = "1.0.0"

COLUMNS = ["key", "tape", "dv_frame", "dv_time", "type", "rows", "frames", "decision", "note",
           "proposed", "verdict", "dvd_time", "from", "stills"]
# The actions that propose doing something; one of these with no decision is
# new work.
PROPOSING = ("splice", "recapture", "repair", "inspect", "missed")
LOOSE_FRAMES = bf.LOOSE_FRAMES


def decided_rows(root: str) -> list[dict]:
    """Every decision of a tree, one row each: the plans' decided items with
    the finding each was decided on, then the confirmed defects no plan item
    holds any more (decided in an earlier build)."""
    rows = bf.plan_rows(root)
    by_key = {bf.item_key(r): r for r in rows}
    out, seen = [], set()
    for key, dec in sorted(bf.shared_decisions(root).items()):
        r = by_key.get(key)
        if r is None or not (dec.marks or dec.note):
            continue
        seen.add(key)
        out.append(record_row(root, key, r, ",".join(dec.marks), dec.note, "plan"))
    for e in bf.read_confirmed(root):
        if e.get("key") in seen:
            continue
        stills = [os.path.join(root, bf.CONFIRMED_STILLS, e["tape"], s)
                  for s in (e.get("stills") or "").split(";") if s]
        finding = {}
        try:
            import json
            finding = json.loads(e.get("finding") or "{}")
        except ValueError:
            pass
        out.append({"key": e["key"], "tape": e["tape"], "dv_frame": e.get("dv_frame", ""),
                    "dv_time": e.get("dv_time", ""), "type": e.get("type", ""), "rows": e.get("rows", ""),
                    "frames": e.get("frames", ""), "decision": e.get("marks", ""),
                    "note": " ".join((e.get("note") or "").split()),
                    "proposed": finding.get("action", ""), "verdict": finding.get("verdict", ""),
                    "dvd_time": finding.get("dvd_time", ""), "from": "confirmed_defects.tsv",
                    "stills": ";".join(stills)})
    return out


def record_row(root: str, key: str, r: dict, decision: str, note: str, origin: str) -> dict:
    return {"key": key, "tape": r["tape"], "dv_frame": r.get("dv_frame", ""), "dv_time": r.get("dv_time", ""),
            "type": r.get("type", ""), "rows": r.get("rows", ""), "frames": r.get("frames", ""),
            "decision": decision, "note": " ".join(note.split()), "proposed": r.get("action", ""),
            "verdict": r.get("verdict", ""), "dvd_time": r.get("dvd_time", ""), "from": origin,
            "stills": ";".join(os.path.join(root, r["tape"], s) for s in (r.get("stills") or "").split(";") if s)}


def write_record(path: str, root: str, rows: list[dict]) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as fh:
        fh.write(f"# Dropout review decisions, taken from {os.path.abspath(root)}\n")
        fh.write(f"# on {datetime.now(timezone.utc).isoformat(timespec='seconds')} by decision_record.py "
                 f"{__version__}. One row per decided item: what was decided (decision, note) on the\n")
        fh.write("# finding as it then stood (proposed, verdict). Compare a later build with:\n")
        fh.write(f"#   decision_record.py compare --record {os.path.abspath(path)} --root TREE\n")
        w = csv.DictWriter(fh, COLUMNS, delimiter="\t", quoting=csv.QUOTE_NONE, escapechar="\\",
                           lineterminator="\n")
        w.writeheader()
        for r in rows:
            w.writerow({k: str(r.get(k, "")).replace("\t", " ").replace("\n", " ") for k in COLUMNS})
    os.replace(tmp, path)


def read_record(path: str) -> list[dict]:
    with open(path, encoding="utf-8") as fh:
        return list(csv.DictReader((l for l in fh if not l.startswith("#")), delimiter="\t",
                                   quoting=csv.QUOTE_NONE, escapechar="\\"))


def proposal_box(action: str) -> str:
    """The box a proposal is (splice, recapture, repair, ignore), or the
    action itself for one that proposes no box (inspect, missed)."""
    return bf.proposed_box({"action": action}) or action or "-"


_span = bf._event_span


def match(record: list[dict], rows: list[dict]) -> dict[int, tuple[dict, str]]:
    """Which finding of the build each recorded decision is about
    (build_dropout_findings.match_by_event, as the build itself carries
    decisions)."""
    return bf.match_by_event(record, rows)


def nearby(e: dict, rows: list[dict]) -> str:
    """The findings of another kind on a lost decision's frames (within
    LOOSE_FRAMES): the moment found again, but reported differently."""
    s = _span(e)
    if s is None:
        return ""
    _, a, b = s
    hits = []
    for r in rows:
        rs = _span(r)
        if r["tape"] == e["tape"] and rs and rs[1] <= b + LOOSE_FRAMES and a <= rs[2] + LOOSE_FRAMES:
            hits.append(f"{bf.item_key(r, tape=False)} {(r.get('action') or '-').upper()}")
    return "; ".join(hits)


def compare(record: list[dict], rows: list[dict]) -> dict[str, list]:
    """The differences between a build and the recorded decisions:
    changed   the proposal is not what it was when the item was decided
    verdict   the same proposal, but the verdict behind it changed
    lost      a decided item the build does not find
    new       a finding that proposes something, with no recorded decision
    overruled the proposal is unchanged and the decision still differs from
              it (decided against it last time: not new, listed for
              completeness)"""
    found = match(record, rows)
    out: dict[str, list] = {"changed": [], "verdict": [], "lost": [], "new": [], "overruled": [], "agree": []}
    used = set()
    for i, e in enumerate(record):
        if i not in found:
            out["lost"].append((e, None, nearby(e, rows)))
            continue
        r, how = found[i]
        used.add(id(r))
        old, new = e.get("proposed", ""), r.get("action", "")
        marks = [m for m in (e.get("decision") or "").split(",") if m]
        if old != new:
            out["changed"].append((e, r, how))
        elif (e.get("verdict") or "") != (r.get("verdict") or ""):
            out["verdict"].append((e, r, how))
        elif proposal_box(new) not in marks:
            out["overruled"].append((e, r, how))
        else:
            out["agree"].append((e, r, how))
    for r in rows:
        if id(r) not in used and r.get("action") in PROPOSING:
            out["new"].append((None, r, ""))
    return out


def _decision(e: dict | None) -> str:
    if not e:
        return "-"
    d = (e.get("decision") or "").replace(",", " + ") or "(note only)"
    return d + (f' -- "{e["note"]}"' if e.get("note") else "")


def _agrees(e: dict, r: dict) -> str:
    marks = [m for m in (e.get("decision") or "").split(",") if m]
    return "agrees with your decision" if proposal_box(r.get("action", "")) in marks \
        else "differs from your decision"


def _stills(root: str, r: dict) -> str:
    return " · ".join(f"[{i + 1}]({os.path.join(root, r['tape'], s)})"
                      for i, s in enumerate(x for x in (r.get("stills") or "").split(";") if x))


def _then(e: dict) -> str:
    return " · ".join(f"[{i + 1}]({s})" for i, s in enumerate(x for x in (e.get("stills") or "").split(";") if x))


def not_yet_decided(diff: dict[str, list], root: str) -> list[dict]:
    """The findings of diff["new"] -- proposing something the record holds
    no decision for -- that the tree's plans have not decided since."""
    decided = bf.shared_decisions(root)
    return [r for _, r, _ in diff["new"]
            if not any(m in bf.DECISION_MARKS for m in (decided.get(bf.item_key(r)) or bf.Decision((), "")).marks)]


def report(diff: dict[str, list], record_path: str, root: str) -> str:
    n = {k: len(v) for k, v in diff.items()}
    waiting = len(not_yet_decided(diff, root))
    lines = [f"# Decisions against this build", "",
             f"Record: {os.path.abspath(record_path)}  ",
             f"Build:  {os.path.abspath(root)}  ",
             f"Checked {datetime.now(timezone.utc).isoformat(timespec='seconds')}", "",
             f"- {n['changed']} decided item(s) whose proposal changed",
             f"- {n['verdict']} with the same proposal but a changed verdict",
             f"- {n['lost']} decided item(s) this build does not find",
             f"- {n['new']} finding(s) proposing something the record holds no decision for: "
             f"{n['new'] - waiting} decided since, {waiting} not yet",
             f"- {n['overruled']} unchanged, where your decision overrode the proposal (as before)",
             f"- {n['agree']} unchanged, agreeing with your decision", ""]
    if diff["new"]:
        by_tape: dict[str, dict[str, int]] = {}
        for _, r, _ in diff["new"]:
            t = by_tape.setdefault(r["tape"], {})
            t[r["action"]] = t.get(r["action"], 0) + 1
        lines += ["New findings by tape (listed in full below):", "",
                  "| tape | " + " | ".join(PROPOSING) + " |", "|---|" + "---:|" * len(PROPOSING)]
        lines += [f"| {bf.short_tape(t)} | " + " | ".join(str(c.get(a, 0)) for a in PROPOSING) + " |"
                  for t, c in sorted(by_tape.items())]
        lines.append("")

    def item(e, r, how, extra=""):
        head = e or r
        out = [f"- {head.get('key') or bf.item_key(r)}"]
        if e:
            out.append(f"  - you decided: {_decision(e)}")
            out.append(f"  - then: {(e.get('proposed') or '-').upper()} ({e.get('verdict') or '-'}"
                       f"{', DVD ' + e['dvd_time'] if e.get('dvd_time') else ''}) {_then(e)}")
        if r:
            out.append(f"  - now:  {(r.get('action') or '-').upper()} ({r.get('verdict') or '-'}"
                       f"{', DVD ' + r['dvd_time'] if r.get('dvd_time') else ''}) {_stills(root, r)}"
                       + (f" -- matched by {how}" if how and how != "same item" else ""))
        if extra:
            out.append(f"  - {extra}")
        return out

    sections = [
        ("changed", "Proposal changed", "What the build proposes is not what it proposed when you decided.",
         lambda e, r: _agrees(e, r)),
        ("verdict", "Verdict changed, proposal the same", "", None),
        ("lost", "Decided, not found by this build", "No finding of this build is the recorded moment "
         f"(the same item, or the same kind within {LOOSE_FRAMES} frames).",
         lambda e, r: ""),
        ("new", "New findings that propose something", "No recorded decision is about these.", None),
        ("overruled", "Unchanged, decided against the proposal", "As last time; for completeness.", None),
    ]
    for key, title, blurb, extra in sections:
        if not diff[key]:
            continue
        lines += [f"## {title} ({len(diff[key])})", ""] + ([blurb, ""] if blurb else [])
        for e, r, how in sorted(diff[key], key=lambda x: ((x[0] or x[1])["tape"], int((x[0] or x[1]).get("dv_frame") or 0))):
            if key == "lost":
                lines += item(e, r, "", f"on these frames now: {how}" if how else "nothing on these frames now")
            else:
                lines += item(e, r, how, extra(e, r) if extra else "")
        lines.append("")
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("snapshot", help="write a tree's decisions to a record (reads the tree only)")
    s.add_argument("--root", required=True, help="the findings tree the decisions were made on")
    s.add_argument("--out", required=True, help="the record to write (.tsv), outside the tree")
    s.add_argument("--force", action="store_true", help="replace an existing record")
    c = sub.add_parser("compare", help="check a build against a record")
    c.add_argument("--record", required=True)
    c.add_argument("--root", required=True, help="the findings tree to check")
    c.add_argument("--report", help="where to write the report (default: DECISION_CHECK.md in the tree)")
    r = sub.add_parser("restore", help="put a record's decisions into a tree's decision ledger")
    r.add_argument("--record", required=True)
    r.add_argument("--root", required=True, help="the findings tree whose ledger takes them")
    args = ap.parse_args(argv)

    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        ap.error(f"no such tree: {root}")
    if args.cmd == "snapshot":
        out = os.path.abspath(args.out)
        if os.path.commonpath([out, root]) == root:
            ap.error("the record must be written outside the tree it is taken from")
        if os.path.exists(out) and not args.force:
            ap.error(f"{out} exists; --force to replace it")
        rows = decided_rows(root)
        write_record(out, root, rows)
        counts: dict[str, int] = {}
        for r in rows:
            for m in (r["decision"] or "(note only)").split(","):
                counts[m] = counts.get(m, 0) + 1
        print(f"{len(rows)} decision(s) recorded in {out}: "
              + ", ".join(f"{v} {k}" for k, v in sorted(counts.items(), key=lambda x: -x[1])))
        return 0

    if args.cmd == "restore":
        record = read_record(args.record)
        rows = bf.plan_rows(root)
        # A ledger decision that is still the record's -- the same event, the
        # same boxes and note -- was made on the proposal the record holds, so
        # it takes that proposal and verdict, before the plans' decisions are
        # recorded below: whatever filled it in since, from the findings of
        # the day, would hide a change in what the finding proposes.
        entries = bf.read_review_ledger(root)
        backfilled = 0
        by_entry = bf.match_by_event(entries, [dict(r, action=r.get("proposed", "")) for r in record])
        for i, (rec, _) in by_entry.items():
            e = entries[i]
            same = (rec.get("decision") == e.get("marks")
                    and " ".join((rec.get("note") or "").split()) == " ".join((e.get("note") or "").split()))
            # A decision made or kept on the review page was made on the
            # proposal it holds, whatever the record says.
            if same and e.get("source") != "page" and rec.get("proposed") \
                    and (e.get("proposed"), e.get("verdict")) != (rec.get("proposed"), rec.get("verdict", "")):
                e["proposed"], e["verdict"], e["source"] = rec.get("proposed", ""), rec.get("verdict", ""), "record"
                backfilled += 1
        if backfilled:
            bf.write_review_ledger(root, entries)
        # Decisions made in the tree's plans go into the ledger next: the
        # record only adds where the plans and the ledger have none.
        bf.record_review_ledger(root, rows)
        entries = bf.read_review_ledger(root)
        decided = bf.shared_decisions(root)
        cands = [{"key": e["key"], "tape": e["tape"], "dv_frame": e["dv_frame"], "dv_time": e["dv_time"],
                  "type": e["type"], "rows": e["rows"], "frames": e["frames"], "marks": e["decision"],
                  "note": e["note"], "decided_at": f"restored from {os.path.basename(args.record)}",
                  "proposed": e.get("proposed", ""), "verdict": e.get("verdict", ""), "source": "restored"}
                 for e in record]
        known = bf.match_by_event(cands, entries)          # the ledger already holds this event's decision
        now = bf.match_by_event(entries + cands, rows)
        added = [c for j, c in enumerate(cands)
                 if j not in known and (now.get(len(entries) + j) is None
                                        or bf.item_key(now[len(entries) + j][0]) not in decided)]
        bf.write_review_ledger(root, entries + added)
        print(f"{len(added)} decision(s) from {args.record} added to {os.path.join(root, bf.REVIEW_LEDGER)} "
              f"({len(entries)} already there; {backfilled} given the proposal they were decided on, from it). "
              f"Write the plans to carry them:\n"
              f"  {os.path.join(os.path.dirname(os.path.abspath(__file__)), 'build_dropout_findings.py')} "
              f"--root {root} --write-plans")
        return 0

    try:
        record = read_record(args.record)
        diff = compare(record, bf.listed_rows(root))
        path = args.report or os.path.join(root, "DECISION_CHECK.md")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(report(diff, args.record, root))
    except (OSError, ValueError, KeyError) as exc:
        print(f"[ERROR] decision check failed: {exc}", file=sys.stderr)
        return 2
    waiting = len(not_yet_decided(diff, root))
    attention = sum(len(diff[k]) for k in ("changed", "verdict", "lost")) + waiting
    print(f"Decisions, against the {len(record)} in {os.path.basename(args.record)}: "
          f"{len(diff['agree']) + len(diff['overruled'])} unchanged, {len(diff['changed'])} proposal(s) changed, "
          f"{len(diff['verdict'])} verdict(s) changed, {len(diff['lost'])} not found; {len(diff['new'])} "
          f"finding(s) proposing an action it holds no decision for -- {len(diff['new']) - waiting} decided "
          f"since, {waiting} not yet")
    print(f"  {'Look at' if attention else 'Report:'} {path}")
    return 1 if attention else 0


if __name__ == "__main__":
    raise SystemExit(main())
