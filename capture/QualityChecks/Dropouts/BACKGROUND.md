# Dropout tools: technical background

How the dropout tools reach their verdicts, the files a findings tree keeps,
how a build works, and the detector's thresholds.
For how to use the tools, see the [guide](README.md).

## The findings tree: `build_dropout_findings.py` and its companions

These tools build a findings tree from a capture alone, and use a DVD
transfer of the same tape where one exists.

| Tool | What it does |
|---|---|
| [`build_dropout_findings.py`](build_dropout_findings.py) | Builds findings, stills and review plans from scans and glitch marks. |
| [`judge_dropouts.py`](judge_dropouts.py) | Compares events against an aligned DVD, or records them as `not compared`. |
| [`blink_align.py`](blink_align.py) | Checks and changes a pair's alignment through blink comparisons. |
| [`decide_dropouts_gui.py`](decide_dropouts_gui.py) | Reviews findings in the browser and saves decisions to the plans. |
| [`compare_capture_units.py`](compare_capture_units.py) | Reviews the differences between two captures of the same tape. |
| [`preview_repairs.py`](preview_repairs.py) | Previews repairs and lets you mark missed damage. |
| [`apply_repairs.py`](apply_repairs.py) | Applies accepted repairs to a copy, verifies it, and prints copy-back commands. |
| [`review_repairs.py`](review_repairs.py) | Shows repaired places as stills and in slow before/after playback. |
| [`dv_repair_toggle.py`](dv_repair_toggle.py) | Switches archived frames between repaired and as-captured states. |
| [`dv_repair_view.py`](dv_repair_view.py) | Displays each archived repair, its surrounding frames and its record; `--list` prints text. |
| [`build_hi8_dropout_findings.sh`](../../../examples/build_hi8_dropout_findings.sh) | Example collection settings for capture, DVD and donor mappings; `--dry-run` shows the plan. |

The [DV repair guide](../../../dv/REPAIR.md) covers previews, application,
verification and undo. The toggle tool can run beside the archive without the
repository. The repair viewer can too, with Python 3, tkinter and FFmpeg.

### Review findings and compare captures

The findings page's **blink this moment** button (`b`) opens a blink at the
finding. Saving installs the reading, records whether the shown frame matches,
and returns to the finding. An alignment correction makes the tape due for a
rebuild.

With **DV with: donor** selected, the blink checks the other capture instead.
Its save records the matching donor frame or the correction needed to splice
from it; it leaves the DVD alignment unchanged.

`compare_capture_units.py` shows moments flagged in either capture, with
surrounding frames. Choose damage in one, the other, both, or neither. Moving
past a moment without a verdict records the default, neither. Overscan-only
moments are counted separately. `report` summarizes the verdicts in `REPORT.md`.

The second capture is placed against the first by matching pictures, including
where one lost frames. A rebuild can run while the page is open: new stills
use their own `stills/<tape>/<version>/` folder and updates are installed
between page reads. If a verdict is refused because the page is stale, reload
it before continuing.

### Files in the findings tree

The tree is `$VIDEO_PRESERVATION_ROOT/dropout_detections`
(`~/VideoPreservation/dropout_detections` by default):

```
<root>/
  <tape>/                         findings.tsv, stills, events.json, verdicts.json, recapture/, timeline/
  REVIEW_PLAN.md, RECAPTURE_PLAN.md
  confirmed_defects.tsv           every splice, recapture and repair decided, kept whatever a rebuild finds
  review_decisions.tsv            every decision (ignore, misaligned and notes too), with the event it was made on
  confirmed/<tape>/               the stills each of those was decided on
  _inputs/<tape>.scan.json        the full-tape scans, kept and reused
  _inputs/<tape>.series/          every frame's figures from that scan (detect_dropouts.py --series)
  alignment/<pair>.alignment.json a DVD pair's working alignment, changed only by blinks
           <pair>.review/          the points the DVD comparison proposes, with their stills
           <pair>.declined.json    points a blink replaced
  blinks/                          blink walks and runs, their saves beside their frames
```

**Confirmed defects outlive a rebuild.** Ticking splice, recapture or repair
says the defect was seen in the stills and needs work. A rebuild can find the
same defect a frame or two off -- a different plan item -- or not find it at
all, and the plans are rewritten from what it finds. So each such decision is
also kept in `confirmed_defects.tsv`, with the finding it was made on and
copies of its stills under `confirmed/`. The review page writes it as you
decide.

A rebuild, and every regeneration of the plans, first adds any decision typed
into a plan by hand. The plans then put each confirmed decision back on the
finding that is the same defect: same tape and kind, within two frames, on
overlapping rows. One no finding matches is listed, still decided, under
"Confirmed defects this build did not find" in both plans. Deciding a
confirmed defect ignore, or clearing its boxes on the review page, withdraws
it.

**Every decision follows its event.** A plan carries a decision only to an
item whose text is unchanged, and a rebuild that finds an event a row wider, a
frame longer or a frame earlier writes different text. So every decision,
ignore, misaligned, undecided and a note included, is also kept in
`review_decisions.tsv` with the event it was made on. It is recorded at the
same moments as the confirmed defects.

When the plans are written, an item with no decision of its own takes the one
made on its event, matched the same way as a confirmed defect: the same item,
the same kind within two frames on overlapping rows, or overlapping frames.
Each event is matched at most once. A decision whose event a build does not
find waits in the ledger until a later build finds it again. A decision
cleared on an item still in the plan is withdrawn.

A rerun never asks again about a moment already decided.

**Outside the DVD transfer.** A DVD made from a tape often starts or stops at
a different moment from a capture of it. An event whose frames mostly fall
before the DVD's first frame or after its last has nothing to be compared
with. It is not measured: a measurement would read the DVD frames nearest the
end, from another moment, and call the event absent.

It gets the verdict `not compared`, as on a tape with no DVD, and a recapture
is offered with its outcome unknown. It adds no break anchor or alignment
point. Its stills show the DV frames beside tiles saying there is no DVD
frame. An event only a frame or two over an end (the DVD's picture starts a
few frames after its audio) is judged on the frames the DVD has. Which events
are outside is settled together with the break anchors.

The anchors move the model, the model decides what is covered, and only a
covered event's break may add an anchor, so the two are recomputed until they
agree. An event is then judged against the DVD exactly when its moment, mapped
by the model the verdicts use, is inside the transfer. If they never agree,
the run stops and names the events involved. The last picture is found by
searching back from the end, since a transfer's audio can run on past it.

Nothing was measured, so the verdict is saved as not measured, and the next
run settles it again without reading either transfer. The judge's log names
the span the DVD covers.

**A capture on its own.** Every event is listed with its stills, most severe
first, verdict `not compared`, the stills showing the DV alone. Whether a
defect is on the tape or that playback's cannot be told from one capture, so a
recapture is offered with its outcome unknown in advance ("source unknown: a
recapture may or may not help"), with the in-place repair named for when it
does not help. An event on the top line of the picture, in the overscan, is
`minor`.

A donor (`--donor`, another capture of the tape) works as it does with a DVD:
clean where the capture is damaged, the event becomes a splice.

**Two captures of one tape.** No DVD is needed, and none is needed for a
second capture to count. Two captures are compared both ways: each is built
as its own subject with the other as its donor, so a defect in either is
looked for in the other -- found on the same frames in both, it is the
tape's; clean in the other, it is a splice from it. Each gets its own
folder, findings and decisions. The example build script does this from its
donor table, which names each pair once.

**With a DVD transfer.** The events are also judged against the DVD through
the pair's **working alignment**: the findings tree's own copy of the DV/DVD
alignment, `alignment/<pair>.alignment.json`. It starts as the alignment the
first build used, every later build judges against it, and only a blink's
save changes it. Whether the defect is on the DVD can depend on
the alignment being right, and a still cannot settle that -- it shows how
bad a defect is, not that the two rows are the same moment. So:

- The comparison's proposed points -- where the two transfers lined up at a
  recording break or at a defect both carry -- are places to blink, never
  offsets to take. They wait in `alignment/<pair>.review/` until
  `blink_align.py --proposals` (or a survey) blinks them; a proposal is
  settled once a blink has measured or confirmed the alignment at its moment.
- Only a blink's save changes a working alignment (`blink_align.py`: nudged,
  it replaces the point it was placed at; at nudge 0 it confirms it).
- In the GUI and the plan, tick `misaligned` when the DV and DVD rows are not
  the same moment, or the verdict hangs on whether they are: `blink_align.py
  --repairs` blinks those moments, and a rebuild judges them again against the
  corrected alignment.

  It blinks a decided splice or recapture too where nothing vouches for the
  DVD frame it rests on: in a step of the alignment at a break, or where the
  comparison's own alignment check (the picture a second either side, within
  three frames) is not recorded in verdicts.json (`alignment_held`) as holding
  on both sides -- its status alone does not say, as "ok" is also one side
  checked alone, an anchor's or a blink's.

  Elsewhere the survey has blinked the model every few minutes and the verdict
  searched six DVD frames either side, so a blink could not change it. When a
  verdict lacks `alignment_held`, its finding needs a blink until the tape is
  rebuilt. A repair is made on the DV's own frame and needs no blink:
  `preview_repairs.py` shows it beside its fill.

Every blink of a finding uses the frame shown large beside the DVD in its
stills: `shown_frame` in `findings.tsv`. This is the event's worst frame, or
the frame that kept it in the findings. The blink therefore checks the frame
that was judged, which may differ from the event's first frame.

If `shown_frame` is missing, run
`build_dropout_findings.py --root TREE --add-shown-frames`. It reads each tape's
`verdicts.json` without judging the events again.

A finding the DVD comparison leaves `misaligned` -- it could not tell the DVD row is the same moment -- is blinked before it is decided (`blink_align.py --misaligned`, or "blink this moment" in the GUI). A blink reading within 10 s on the same stretch of the alignment settles it: the tape is then due a rebuild, and the judge, trusting the blink over the picture check that failed, gives the finding a verdict.

`blink_align.py` modes: `--survey [MINUTES]` (a blink either side of each
break, one every MINUTES between -- 3 unless given -- the open points and
proposals, and bisections that locate a jump), `--proposals`, `--points`
(working points no blink has measured or confirmed), `--misaligned`,
`--repairs`, `--changes` (where the working alignment moved furthest from the
archive's; the default), `--at`/`--anchors`. With `--walk` the blinks open in
the browser one after another, each save recorded as you go -- a **walk** --
and `--install` installs saves made outside a walk.

A moment the working alignment already holds a blink reading for counts as
covered, whichever tree's blink folder the save came from. How a walk behaves
is described under [How a build works](#how-a-build-works).

**DVD transfers are references, not subjects.** A DVD transfer is only ever the
reference a DV capture is judged against; its own dropouts are not looked
for, so the comparison with a DVD runs one way. The build and judge read the subject as raw DV, and the detector's
thresholds are calibrated for DV. They do not scan a DVD as the subject and
judge its events against a DV reference.

## How a build works

File names carry the tape and the DV time, so a folder listing is the tape's
timeline and files from every run and every source sort together.

A rebuild is made in a staging folder and published only when every step has
succeeded -- the old folder steps aside, the new one takes its place, and only
then is the old one removed, so a failure at any point leaves the previous
folder as it was, and a run interrupted between the two renames leaves the
reviews in `<tape>.previous`, where the next run reads them (a full scan is
likewise kept only once complete; the plans ignore `.building` folders and
read a `.previous` one under the tape's own name while its folder is absent).

A proposed point is deliberately **not** an input to the next build: what the
next build reads is the pair's working alignment,
`alignment/<pair>.alignment.json`, which only a blink changes.
`build_dropout_findings.py --alignment-in-use <archive alignment.json>` prints
the file a build of that pair should measure against: the working copy under
the root, else the archive file.

A proposed point waits in `alignment/<pair>.review/`, with the stills that
proposed it, until a blink settles it, and is carried forward with them when
the tape is rebuilt, so that a changed threshold, an event that dropped out or
a cluster that chose another representative cannot quietly retire it -- unless
the rebuild proposes the same landmark again (on the same side, for a break's
two anchors), or a blink has measured, confirmed or replaced it.

Within half a second and a frame of offset is the same landmark, since a
rebuild measures it a few milliseconds away.

### Working and archived alignments

The archive's copy of an alignment, which
`build_dropout_findings.py --copy-alignments` writes from the working one, is
what `compare/dual_compare.sh` and `dv/dv_annotate.sh`
start their sessions from, but only at the file sizes it records (a trimmed
or rebuilt file is another timeline). `blink_align.py` records the sizes of
the files a blink was made on when it installs the blink, so new sizes are a
change `--copy-alignments` copies too; `lib/alignment_sidecar.py record-sizes` records
them in an alignment a rebuild left behind, where a blink since vouches for it.

`--copy-alignments` checks every pair before it writes anything, and copies
nothing if any pair is not ready: a working alignment holding a point no
blink passed is not the one a build would use, and a copy beside the DVD
holding a point the working alignment lacks, which no blink replaced, has
changed since the tree took it. It shows each pair's change, asks before
writing, and keeps each old copy beside it as `alignment.json.bak-<time>`.

An installed point changes nothing until the tape is rebuilt. `REVIEW_PLAN.md`
opens by naming every tape whose verdicts were judged with a model its next
build would not use, with the command, until those tapes are rebuilt. A
rebuild reuses the kept `_inputs/<tape>.scan.json` and judges every event
again against the working alignment, so it costs minutes a tape rather than a
scan.

The judge records that model in `verdicts.json` (`alignment_points_judged`):
the alignment file's points and the break anchors it measured in that run,
which it adds before judging.

A tape is due when a point has been installed that the model lacked, or when a
point it used has since been declined; a break anchor still waiting for a
blink is not a change, since the next build measures it and uses it again, and
neither is a new point lying on the judged model (where a blink saved at nudge
0 is stored), since a knot on a straight segment leaves the model exactly as
it was.

Any other change counts, however small: mapped times are rounded to frames, so
a fraction of a frame can move a window by one. A declined point is kept out
of the model and not proposed again, matched as the same landmark -- within
half a second and a frame -- because a rebuild measures it afresh and lands a
few milliseconds away.

The decline also reaches the event that proposed it: an event judged on DVD by
a match at a declined offset is judged inconclusive instead (and filed under
INSPECT), since the reviewer did not see the same moment there and a nearby
defect of the same kind on the DVD -- a line at another row, a pan's combing
-- is easy to match.

The builds read `alignment/<pair>.declined.json` through a validated reader,
and refuse to judge when it cannot be read (broken JSON, the wrong shape, an
entry without a numeric `secs` and `offset`): judging as though nothing were
declined would put rejected anchors back into the verdicts.

### Check changed alignment regions

A still shows one frame pair; a blink shows whether the model holds across
consecutive frames. Before `--copy-alignments` copies an accepted alignment
back to the archive, `blink_align.py --changes` (the default) finds, for each pair, the
stretches where the working alignment differs from the archive's by a frame or
more, and runs `compare/blink_compare.sh` at the largest of them (three per
pair by default) with the working model's offset.

If the working model is right the pairs match at nudge 0; the index page gives
how many frames the archive's model differs by at each region. `--list` prints
the regions without extracting anything; the blinks go under
`<root>/blinks/<timestamp>/`, and the index page opens in the browser
(`--no-open` leaves it closed).

The regions are exact: both models are straight between their points, so their
difference is evaluated at every point of either and a region's ends are the
crossings of the threshold, however brief the change. A frame is the pair's
own: the DV is probed for NTSC or PAL, and a pair whose DV cannot be read is
reported and skipped.

Each blink's strip is wide enough to nudge to the archive model's frame with a
second to spare (two seconds at least), and is placed as near the region's
peak as keeps the whole strip, and a second more, inside its stretch and clear
of every step in either model.

A step is a span where the offset changes faster than tape drift can (0.6
frame a second) -- the two anchors of a recording break, or a splice in the
capture -- and a blink reaching across one shows two scenes that no nudge
lines up.

Where no gap between steps is long enough, the blink goes to the middle of the
longest gap with its strip narrowed to fit, and when the narrowed nudge can no
longer reach the archive model's frame the listing and index page say so.

Two options blink chosen moments instead of the regions, through the same
index and the same `--install`. `--at TIME` (repeatable, with one tape named)
blinks that DV time centred on the working model, and says when its strip
reaches a break or splice.

`--anchors` blinks every accepted break anchor of the named tapes (or of every
changed tape) centred on the anchor with its own offset: the break's edge on
both transfers, so the frames on the anchor's side -- the note says which --
show whether it pairs the same pictures. A save there lands on the anchor's
own moment, so installing it replaces the anchor (or, at nudge 0, records the
confirmation on it).

### Save and install blink readings

A blink is also where a correction is made. Nudge until the pairs match and
press Save Offset (at nudge 0 too, to confirm the working model there). The
browser can only save into its download folder, so it downloads
`alignment.json` (then `alignment (1).json` and so on) to `~/Downloads`;
`blink_align.py --install` installs each download into its pair's working
alignment as an accepted point whose source is the blink (`saved_by
blink_compare.sh, <blink folder>`, reviewed by eye), so `--copy-alignments`
copies it to the archive with the others.

Its provenance is the one `dv_annotate.sh` and chapter seeding keep, which the
judge's points are not. A save `--install` has handled is moved out of the
download folder into the blink folder it came from
(`saved_offset_<time>.json`; an earlier save of the same moment as
`superseded_offset_<time>.json`), so the evidence sits beside the frames it
was judged on; one left uninstalled stays in the download folder for another
run.

A blink decides only the point it was made to check. Nudged and sitting on a
point (within 0.1 s), it replaces that point, which is recorded in
`<pair>.declined.json`; installing asks nothing.

A nudged blink that disagrees by half a frame or more with another point
within ten seconds, on the same side of every break, does not touch it: in a
walk the point's own check is put next, at its own moment with its own offset,
and the check decides it (at nudge 0 both stand -- the offset really changes
there; nudged, the point is replaced).

Outside a walk `--install` says so, and a point already measured or confirmed
by a blink is marked `contested_at`, which puts it back on the list `--points`
and a survey blink.

A blink saved at nudge 0 confirms the model and contradicts nothing; saved
within 0.1 s and a frame of an existing point, it is recorded on that point
(`blink_confirmed_at`, `blink_confirmed_by`) rather than added beside it, and
the point takes the blink's `extraction_revision` so that `dv_annotate.sh` and
chapter seeding use it, its offset staying as it was measured.

A blink saved at nudge 0 away from any point -- within half a frame of the
model, since nudges are whole frames -- is stored exactly on the model's line,
with the blink's own reading kept in `blink_confirmed_offset` and
`blink_confirmed_secs`, so it asks for no rebuild; a nudged one does. The
archive's points are replaced only by their own check. Installing again is
harmless; the latest save for a moment wins.

A walk installs each tape's saves itself as soon as it moves onto another
tape, and the rest when it ends (`--no-install` leaves them for `--install`):
what installing prints goes to the terminal and to the walk's `import.log`,
and the bar of the next blink sums it up -- installed, confirmed, points left
to check, and any error in red -- so a problem shows while the tape is fresh.

A break's anchors pair the DV's last good frame before it and first good frame
after it with the DVD frames showing the same pictures. Thumbnails find the
moment, but at 16x12 neighbouring frames of slow footage tie, and the DVD's
blank run does not end where the DV's does -- the recorder resumes on its own
terms, and a spliced capture joins two recordings -- so the edge of the tied
run is not the matching frame.

The candidates within four frames of the thumbnail's choice are compared at
full resolution, three frames on the anchor's side of the break at a time,
with a distance that forgives the transfers' levels and their pixel of shift,
and the nearest is taken when it is clearly nearest (at most three quarters of
the next); otherwise the thumbnail's choice stands, as in a static scene. The
detail line says which decided each side.

On the tapes surveyed on 2026-09-23 (`comparisons/break_anchor_check/`), 404
of 450 anchors were decided at full resolution and 55 moved by a frame or
more; at a splice and a break blinked at all four anchors, the full-resolution
anchors agree with the pictures.

### Decide findings in the browser

Every item carries the same boxes in the same order -- `splice` (where another
capture holds the moment), `recapture`, `repair`, `ignore`, `undecided` (not a
decision: ticked when in doubt, it keeps the item among those still to decide,
so the next pass brings it back, while an ignored item stays out of it), and
`misaligned`, ticked when the DV and DVD rows are not the same moment -- and a
note line.

What the item proposes is said on its first line and marked "(proposed)" in
the GUI, never moved to the front. `decide_dropouts_gui.py` decides them
without switching between the plan and an image viewer: it regenerates the
plan, serves the events on this machine only and opens a page in the browser
showing one event's still at a time, tape by tape in the order they occur,
with its other stills a click away and the boxes and note beside it.

Each change is written into `REVIEW_PLAN.md` (and `RECAPTURE_PLAN.md`, where
the event is listed there too) in the lines a text editor would change, so the
plan stays the record; keys move between events and tick boxes. The page can
be limited to one tape, or to the events to act on, those not yet decided,
those marked undecided, those decided, those marked misaligned, or those whose
proposal changed since they were decided.

Each decision is kept with the proposal and verdict it was made on, in
`review_decisions.tsv`. When a rebuild changes what a decided finding
proposes, the page lists it under "proposal changed since decided", with a
line saying what it proposed when you decided. Deciding it again clears the
flag; "keep decision" (key c) keeps the boxes and note as they stand.

`decision_record.py restore` gives each decision that still stands as a record
holds it the proposal it was made on, from the record -- except a decision
made or kept on the review page, which already holds the proposal it was made
on.

A list is made when its tape and filter are chosen, and when the page loads,
and holds still while you work through it: the position counts 1 / 260, 2 /
260, ..., and "previous" goes back to a finding just decided, which leaves
"not yet decided" (or "proposal changed since decided") when the list is next
chosen. Reloaded, the page comes back to the finding it was on, or the next
the list still holds.

To jump to any finding in the list, click its position ("1 / 260") or press g,
type a number and press Enter; Home and End go to the first and the last. A
jump decides nothing on the way. A decision the page could not save is
reported as not saved, and "finished: stop the page" sends it again; the page
does not stop while one is still unsaved.

Moving on and blinking stay at the foot of their column, in sight on a short
screen. Leave the plan closed in any editor while the page is in use, or the
editor's next save undoes the page's.

### Survey the alignment

Every verdict rests on an alignment interpolated between measured points.
An incorrect point can misplace every event between its neighbours, so check
the model as well as the individual findings.

`blink_align.py --survey MINUTES [TAPE ...]` selects:

- a blink wholly on each side of every break, including model steps and
  recording breaks with at least three flat DV frames;
- a blink at the middle of each `MINUTES` interval between breaks, moved clear
  of a break if necessary;
- each alignment point without a measured or confirmed blink, checked at its
  own moment and offset. `--points` selects only these checks.

Survey blinks, point checks and bisections require picture on the DVD too.
A point beyond a partial DVD transfer's end is reported as unavailable;
it does not make the tape count as fully checked.

A wrong point misplaces the DVD all the way to its neighbours, which a blink
elsewhere cannot see: at nudge 0 installing records the confirmation on the
point, nudged it replaces the point with the blink's reading and records the
old one as declined. An archive point is replaced only by its own check, and
only in the working alignment; the archive file changes when `--copy-alignments`
copies the working alignment over it.

Where two neighbouring blink-verified readings of a tape -- blink readings,
points a blink confirmed, saves still waiting to be installed -- differ by
more than a frame plus the drift their distance allows (9 frames an hour; the
drift measured between breaks on these tapes is at most about 5) with no
recording break between them, the offset jumps somewhere in between, and the
DVD transfers run continuously, so the jump is in the DV capture.

The survey bisects it: a blink near halfway -- at the moment of the middle
half of the interval where the DV picture moves most, since a still picture
matches either offset -- centred between the two offsets with a strip that
reaches both, then, in a walk, one again on whichever side still disagrees as
soon as that blink is saved, until the jump lies within four seconds.

A bisection blink is saved by nudging to the side that matches: saved at nudge
0 it would record the halfway offset, which neither side has, so the walk
refuses it.

A save that jumps from the readings on both sides of it, which agree with each
other, with no break between, is questioned instead of bisected towards: the
offset does not step up and back down, so the save is the one out of line,
most often a shot too still for the nudges to differ. The walk refuses it
once, saying why; saving the same nudge again keeps it.

A stretch with no picture between the two readings (a blink there found blank)
explains the jump, as a recording break does. A jump that a survey blink still
to be judged lies inside waits for that blink, which narrows it the same way.

Between breaks the offset drifts a few frames an hour, so with each blink
saved (at nudge 0 too) and installed the model is confirmed or corrected
everywhere an event can fall, and one rebuild then judges every event against
it -- as it will any check added later, whose events fall on the same model.
`--list` counts the blinks, the disk (about 7.5 MB a 60-frame blink) and the
extraction time first.

### Walk through blinks

`--walk`, with any of these ways of choosing blinks, goes through them in the
browser one after another rather than writing an index page: it serves the
first blink with a bar at the foot naming the tape, the moment and how far
through the walk it is, and Save Offset records the save in that blink's
folder (`pending_offset_<time>.json`) and shows the next blink, tape after
tape; `skip, don't save` passes one without saving (a nudge made on it is
dropped, after a confirmation) and `previous` goes back.

A blink pairs whole frames, so where the DV capture gained or lost a single
field the two transfers are an odd number of fields apart and the best pairing
lies between two nudges -- neither lines up.

Click `between two nudges` at the nudge that comes nearest: the walk matches
the blink field by field (40 DV frames against the DVD, each field normalised
for level; kept as `field.json`) and saves the offset where the fields match
-- within three frames of the nudge shown, the fields deciding which two
frames it lies between -- marked `measured_by`, with the nudge shown kept as
`nudged_offset`. A match that turns out to lie on a frame is saved as it is.

It refuses, saving nothing, when the fields show no clear match (both
neighbouring field shifts at least 15% worse) or when the match is more than
three frames from the nudge. Imported, such a save moves the model when it is
a quarter frame or more from it.

`can't tell: move`, for a blink whose picture barely moves, marks the moment
too still (`still.json`) and remakes the blink where the picture moves most
within its range; no later walk makes a blink within two seconds of that
moment. A check of an alignment point cannot move. The blinks are made a few
ahead of the one being looked at, so there is no wait.

A blink needs picture in both strips. Flat or near-black frames containing
only noise cannot be aligned by nudging; dark footage with detail can.

A survey, break-side or bisection blink moves to the nearest usable moment
that still checks its assigned interval or side of the break. Its note names
the original position. If no usable picture is in reach, it is skipped with
`blank.json`, which counts as covered on the next run. A check of a fixed
alignment point in a blank stretch is also skipped.

Ctrl-C stops the walk; rerun the same command with `--output-dir <the walk's
folder>` to carry on, the blinks already made reused and the walk starting at
the first one not saved; a saved blink is made again only when gone back to,
and Save Offset moves on to the next blink not yet saved.

A walk or run reuses saved blinks from earlier runs when they check the same
tape within one second and on the same side of every break. Installed saves
and saves waiting for `--install` both count, including downloads; saves set
aside as `rejected_offset_*` do not.

A survey checks coverage of intervals rather than exact moments. Any saved
blink in a grid interval covers it. A saved blink within 30 seconds on the
required side of a break covers that side.

A survey of every tape can therefore be rerun at any time and asks only for
what is still missing; `--again` includes everything.

A blink's frames are several megabytes. `--install` deletes the frames and
page of each blink it installs, keeping its save (`saved_offset_*.json`) and
the run's `regions.tsv`, which are the record and what a survey counts as
covered (nothing is moved or deleted outside `blinks/<run>/<blink>`, paths
resolved and links not followed); going back to such a blink in a walk makes
it again. `--clean` does the same for every blink already installed.

Blinks with a save still waiting, or none, are left for `--install` or a walk
to carry on. `--install` installs the walk's saves as it does downloads, and
moves each to `saved_offset_<time>.json` beside it.

The `review` column of `findings.tsv` follows event identity: the same kind
within two frames and, for single-field events, overlapping rows. Each review
is used once, with exact frame matches resolved before nearby matches.

Regenerated plans keep decision lines and notes with the event, even if it
moves to another step. For example, a clean donor can move an item from Step 2
to Step 1; shared DVD damage can move it to Step 3. Its decision remains on
the boxes available there.

### Reuse findings and completed analysis

A rebuild never erases a decision or moves one onto another defect. Two
records are one event only when the same detector reported the same frames
from two scans: the same kind, starting within two frames, on overlapping rows
(line), in the same band (field) or over overlapping frames (whole frame); two
hairlines on the same rows half a second apart stay two.

Each tape's `coverage.json` says what the folder covers -- a full scan (with
every event judged, or one representative per cluster), or marks and notes
only -- and the plan repeats it per tape.

A rebuild passes the tape's `verdicts.json` to `judge_dropouts.py --previous`.
It reuses a fully measured verdict and its stills only when these match:

- the judge and imported modules, identified by code hashes;
- the DV and DVD paths, inodes, sizes, modification times and change times;
- thresholds, frame rate and band crop from the scan;
- the model, alignment points, declined points and recording breaks affecting
  the event within 15 seconds.

A verdict that depended on a failed read is measured again.

After a blink only the events between its neighbouring points are measured
again; the log says how many were reused (`Reused:`).

The donor check is lent the same way: an event whose frames, DV and donor
files, shown frame and proposal are those of the last build, under the same
donor code (a hash of the judge and the donor search), keeps its donor result
and donor stills, the banner repainted (`Donor: ... lent by the last build`)
-- the DVD alignment plays no part in it, so a blink does not send a tape's
donors back to be searched.

The plans leave out a line or band on the still frames of a gap on the tape --
between a recording break's last and first good frames, flat in the DV and
flat in the DVD at the same moment -- and say how many (`Set aside:`): neither
capture has a picture there to repair. One a plan or the ledger holds a
decision or a note for stays listed with it, and every decision is recorded
before anything is left out.

Where the DVD has a picture the DV lost the signal, which is damage, and it
stays listed. A point the DVD comparison proposes inside a recording break is
set aside too, as one a blink found no picture at is: the DV's frames there
match at any offset.

### Combine event sources

Each run rebuilds a tape's folder from these inputs:

- `--scan`: a full-tape scan kept under `_inputs/`, with per-frame figures so
  changed rules can be checked without reading the tape again;
- `--events`: events JSON whose `note` identifies the finding's source;
- `--marks`: hand-recorded moments in `glitches.tsv`, with a 30-second scan
  around each mark.

If nothing is detected on a marked frame, or one frame away for player
rounding, the build writes a **MISSED** finding. Its still outlines the marked
frame, shows two frames either side and the DVD beneath, and quotes the note.
An event two frames away is a different moment and does not satisfy the mark.
A miss needs review: it may be damage the detector missed or something other
than a dropout.

A note explicitly describing DVD-only damage, such as "Glitch on DVD, none
on DV", is logged as `DVD only:` instead of becoming a DV detector miss.

A mark the detector answered is shown by the event's own still.

Use `--marks-capture` when the marks were made on another capture of the same
tape. Each mark is located here by matching pictures. Its MISSED still shows
three labelled rows: the marked capture, the frames scanned here, and the DVD.
A glitch found only on the marked capture belongs to that playback and is not
a detector miss here.

If a mark cannot be located, the report shows the marked capture's frames
without claiming a DVD moment.

The DVD is scanned around a missed mark's mapped moment too, since a note may
record a defect seen on the DVD -- "glitch on DVD, none on DV" -- and its
events within three seconds are named on the row and the nearest shown as a
further row of the still.

Events an old scan places beyond the capture's last frame (the tail of a
longer file) are left out and said so -- so the folder is always one
consistent snapshot rather than an accumulation. The `source` column says
which of those a row came from; an event found by several names them all.

```bash
build_dropout_findings.py --dv capture.dv \
    --alignment /path/to/DVDs/<pair>.annotations/alignment.json \
    --scan --marks capture.annotations/glitches.tsv
```

`--donor FILE` (repeatable) names another capture of the same tape. Every
finding, whatever its verdict, and every hand mark is then looked for in the
donor and gets its donor stills and a donor note -- the second capture is
decisive only for a DV-only event, below, and is shown beside the rest.

The donor's matching moment is found by comparing two seconds of frames
before the event jointly. If those frames are unavailable or flat, the two
seconds after it are used instead. Small movements in an apparently static
shot can resolve an offset that one frame alone cannot.

The finer thumbnail then places the good frame before or after the event,
pinning the event's own frames. The donor is scanned at that position.
Donors are examined until one is both pinned and clean there; an uncertain
first result does not hide a certain result from another donor.

Its events are sorted into those falling on the event's own frames in the
donor -- overlapping `[fd, fd + n - 1]`, where a frame either side is near
rather than same, because at thirty frames a second a defect on the next frame
is a different defect -- and those merely near them (within half a second).

A donor clean on the frames -- clean meaning only that this detector finds
nothing there -- makes the event a **SPLICE** candidate (teal): a still of the
event beside the donor's frames at the same moment, to be checked by eye, and
in `findings.tsv` the donor's time and offset, any damage nearby, and the
`dv_replace_frames.sh` command, with `--donor-time` but without `--offset`, so
that tool's own blink alignment settles the frame again on the way in.

A donor damaged on the same frames means two independent playbacks agree, so a
third is unlikely to differ: the event is treated as the tape's -- **REPAIR**
for a one-field event of up to three frames, **ACCEPT** for a whole-frame one
-- and not a recapture; the row and the banners say so.

Both of those conclusions need the event's frames to have been pinned by
picture. Where the pin fails the frames were placed by counting from the run
before the event and are good only to a few frames, which is not close enough
either to call a defect there the same defect or to call the absence of one a
clean splice: the event stays a **RECAPTURE**, and the row says the frames
could not be pinned and what was found near them.

Dropping a recapture is the one conclusion in the review that looking again
cannot undo, so it is drawn only from frames that are certain. An event whose
moment cannot be found in any donor stays a RECAPTURE too. The event's own
stills are repainted with the decided banner, and `verdicts.json` records the
same. Two captures of the same tape are independent playbacks whichever
camcorder made them.

`--write-plans` writes `REVIEW_PLAN.md` at the root from every tape's
`findings.tsv`: first what to settle before judging anything (alignment points
still open, tapes due a rebuild, blinks of a moved alignment), then a count
per tape and one `## Tape <tape>` section for each, oldest first, listing
every event of that tape in the order it occurs on it, whatever its action.

The first bullet under an event says what the judge proposes (SPLICE,
RECAPTURE, REPAIR, INSPECT, MISSED -- each with the decision lines below -- or
MINOR, ACCEPT, which need no decision and are a line each), so a tape can be
worked through from start to end beside the capture.

Each tape's section links its `timeline/` folder: one still per event,
numbered in the order the events occur and named with the action, so opening
the first in an image viewer pages through the whole tape. The heading counts
the events to decide and those that need no decision (MINOR, ACCEPT). Each
item still names its tape on its own line, so a search for a tape and a time
finds it.

With it `RECAPTURE_PLAN.md`: the same RECAPTURE moments tape by tape in tape
order, since a recapture is one playback of a tape, each with what is left if
the recapture is damaged there too (a single-field fill, with the field and
rows, for a one-field event of up to three frames; an edit for a whole-frame
one), the capture file, and what else a recapture would cover (splice
candidates, minor DV-only events).

Each tape's RECAPTURE stills are linked together in `<tape>/recapture/` to be
viewed in one go. In both plans every item links its stills (rows, frames,
donor) and carries nested bullets: a RECAPTURE item's "repair if the recapture
fails here" (the fallback), the donor's state, what found it, then the
decision -- `decide: [ ] recapture  [ ] repair  [ ] ignore` and a `note:`
line.

The boxes are what can be done about the moment, not whether the judge was
right, and they stay in one order on every item so that each is always in the
same place; `splice` is offered wherever another capture holds the moment (a
SPLICE item's proposal, and any other finding the donor was placed for).

The note line is for why -- what the stills showed, what should happen instead
-- and is often the part that matters: a donor clean on the damaged lines but
corrupt elsewhere in the frame is no splice, and a defect both transfers show
is a repair or an ignore however it was filed.

Ticks and notes survive regeneration, carried onto whatever boxes the item
offers then (a plan written before these labels, with `- [x]` ticks or an
`agree` mark, reads as agreeing with the item's proposal; a mark the item no
longer offers is written into the note rather than dropped).

The two plans list the same RECAPTURE moments, and a decision marked in either
is carried to both when the plans are regenerated -- mark it wherever you are
reading; where the two files disagree on a moment, the one edited last is
believed and the disagreement is printed.

## The detector, the judge and their helpers

### `detect_dropouts.py`

The detector combines several signals to flag moments for review:

- Whole-frame average luma (`YAVG`) for dark/blank and flash-like frames.
- Frame-to-frame luma difference (`YDIF`) for spikes of one or two bad frames
  (two or three high-YDIF frames, the luma jumping and coming back) and
  sustained corruption (four or more). A two-frame glitch whose frames are
  garbled in both fields is seen only here: the line scan leaves such a
  frame to these rules.
- Optional horizontal row-band statistics for localized streaks or defects
  that whole-frame averages can hide. The findings build runs it on every
  scan (`--rows 20 --row-floor 15 --row-ratio 3.0 --row-jump 4.5`): a band
  turned to noise in a dim scene changes too little for the default floor
  of 30 levels, and the raised ratios keep ordinary motion out.
- In the line scan (`--lines`), two more tests. A faint line short of the line
  rule's limits is still a dropout at 3.5x the frame's median and an asymmetry
  of 3.0 when it is a line on its own: unlike the lines two above and below in
  its own field, which agree with each other, over 0.3 of the columns where it
  stands out (`--line-relaxed-jump`, `--line-relaxed-asym`,
  `--line-isolation`; combing under motion shifts the whole field and fails
  it).

  And a frame with part of its picture torn into noise -- 10 or more 16x88
  tiles three times rougher, line against its own field's neighbours, than the
  cleanest of the three frames before and the cleanest of the three after
  (`--torn-tiles`) -- is a `corrupt` event (metric `TORN`); torn frames beside
  a whole-frame event widen it.
- Optional edge-energy checks intended to distinguish block corruption from
  ordinary motion.

- Optional field-disparity detection (`--field-bands N`): the mean difference
  between the even and odd lines of each horizontal band, within each frame.
  On a helical-scan tape each field is one head pass over one track, so a
  crease, shed oxide or a momentary head clog damages lines in one field while
  the other field of the same frame is intact; the damaged band's two fields
  disagree sharply for the frame or frames of the defect and agree again at
  once.

  The deciding test is which field changed: each field is compared with its
  own previous copy, and the damaged field must have changed several times
  more than the other (`--field-asym`, default 3). Motion, a pan across fine
  texture and a whip change both fields alike; a head-pass defect changes one,
  and the event names it. The spatial and temporal gates of the row-band mode
  and an edge-sharpness test on the run apply as well.

  On one two-hour Hi8 tape the full scan yields the confirmed one-frame
  dropout at 00:27:58.577 (`even lines, band 2/10`) and nothing else, where
  the whole-frame modes miss it and the row-band mode adds hundreds of motion
  false positives. `--field-dump` prints the per-band values, baseline, jump
  and asymmetry for re-tuning.

Every pass a scan asks for -- whole-frame, line, row bands, sobel, field
bands, and with `--series` the frame metrics and audio -- stops the scan with
an error when ffmpeg ends it with a non-zero status, when a line scan ends
partway through a frame, or when a pass over a whole raw DV stream reads fewer
frames than the file holds (its size over the frame size).

A raw DV file whose size is not a whole number of frames has lost the end of
its last frame and is refused before any pass runs. Read as normal, the
missing frames would hold no events, or every later event would sit on the
wrong frame. The events JSON is written last, once every pass and series has
finished, so a failed scan publishes nothing, and the findings build reports
it as failed and keeps the previous scan.

It probes the source frame rate, supports both DV and processed video, can scan
a selected time range, and can generate scripts for reviewing candidate
events. Thresholds are highly source-dependent; a reported event is only a
candidate for visual inspection.

Generated review scripts are not overwritten by default. Use
`--force-view-script` when deliberately regenerating one after changing the
detection settings.

Run its built-in help for the current options:

```bash
python3 capture/QualityChecks/Dropouts/detect_dropouts.py --help
```

- Per-line detection (`--lines`, needs numpy): the same single-field test per
  scan-line pair, because the glitches recorded by hand are mostly one or two
  lines — a band mean over 24 line pairs dilutes them below any floor.

  Luma disparity against the frame's line median and against the same line's
  median over the previous half second (an edge combed by hand-held shake is
  combed in every frame; a dropout in one); chroma disparity against its own
  median for 4:1:1/4:2:2 sources, where a coloured hairline stands out when
  its luma barely does; the damaged field changed against the previous frame
  and the other not; the change gone again by the next frame; and the damaged
  line found nowhere near its row in the adjacent frames, which an edge
  drifting down the picture is.

  A frame whose median line disparity is far above normal is judged whole, a
  lost head pass. Against a set of hand-recorded `glitches.tsv` marks (20 s
  windows around each), it finds 11 of the 12 placed on the DV within ~30 ms
  of the key press, including a three-frame series, a one-second glitch and a
  whole-frame one, with one unverified mark and a few candidates in the "DVD
  only" windows left for the stills to adjudicate.

  Events name the field and rows, the plane whose gate let each through, and
  the frame medians it was measured against, and export with `--events-json`
  for the judge.
- Every gate a band or field event passes is a test that the band was quiet
  before and is quiet again after.

  A run that reaches the last decoded frame has nothing after it to be quiet
  in, so that test cannot be applied at all, and untested is not treated as
  passed: the run is not reported, and the count of such runs is printed,
  because reading the absent frames as quiet would hand a pan at the end of a
  scan window the one piece of evidence that separates it from a dropout. Scan
  a few seconds further to judge them.
- `--series DIR` keeps everything the passes measured, not only the moments
  they objected to: the frame metrics (all 28 signalstats figures, idet's
  repeated fields and field order, scene-change scores, per-frame plane
  checksums), the line scan's per-frame summaries, the row-band, field-band
  and whole-frame series, and with `--audio` the audio figures, as gzipped
  TSV. A later question -- a cadence rule, a tearing rule, an audio rule -- is
  then calibrated against real tapes without decoding them again.

  Each frame row carries the frame of the file it is and its time, and each
  audio row the time its window covers, since audio windows are not video
  frames and a row number is not a frame number; a seek is included in both,
  so the series address the tape rather than the decode.

  The series also hold each band's horizontal displacement from the frame
  before, which is where a time-base error would show -- one band disagreeing
  with the rest of its own frame, where a pan moves them all alike. No rule
  reads that yet. The DV recording time the camcorder wrote into each frame is
  read for a raw DV stream only: it is a read of fixed-size frames rather than
  a decode, and means nothing for anything else.

### `judge_dropouts.py`

Answers, for each event the detector found, the question that decides what
to do about it: is the same defect on an older DVD transfer of the tape?

- **on DVD** — the defect is on the tape. A recapture cannot help; a
  single-field event may be repairable in place (the event names the field
  and rows the repair needs).
- **DV only** — the DVD shows nothing there. The defect came from that
  playback and a recapture might cure it.
- **same picture** — the DVD carries the same frames through the event
  and no measured signature: what the detector flagged is the footage
  itself (a dark scene, a whip pan, a fence), not a loss. Dismissed.
- **inconclusive** — something is there but short of the signature; look
  with `dual_compare.sh`. Two DV events that are themselves false alarms
  (a fence exciting the corruption detector, a dark scene grazing the blank
  threshold) land here or in DV only: the DVD then shows the same ordinary
  picture, which the side-by-side view settles at once. A measurement that is
  positive on both transfers can also land here, where being positive on
  both settles nothing: a band or a colour disturbance the DVD shows too is
  as consistent with the picture moving as with the tape being damaged.
- **misaligned** — the pictures a second either side of the event do not
  correspond, so the drift model is wrong there (a recording break it does
  not know about) and no verdict is offered. Each side is judged on its
  own; when one side holds and the other fails (a break within the second
  before or after the event) the verdict stands on the side that holds and
  is marked **partial**, in the table, the action line and the still's
  title, so it is checked rather than trusted.

The DVD is located through the pair's `alignment.json` (the blink-confirmed
drift model from `dual_compare.sh`), then by each DVD frame's own timestamp,
because ffmpeg's seek into an MPEG-PS lands a few frames off. The same
measurement the detector used is made on the DVD and judged against the
DVD's own baseline with absolute floors, because the DVD is a softer copy:
MPEG-2 attenuates a defect and smears it across the B-frames that reference
the damaged picture, and the DVD recorder clips the overload flash before a
signal loss and mutes to grey.

A whole-frame event (blank, flash+blank, corrupt, spike) is also judged by the
pictures either side of it, because that is what decides a signal loss or a
recording break, and the drift model cannot: the DVD recorder mutes and
resumes on its own terms, so the gap differs in length between the two
transfers and the alignment offset differs on the two sides of it.

Interpolating across the break, the model compares the DV's loss with DVD
frames still showing the picture before it and reads DV only.

So the judge walks outward from the event to the last good DV frame before it
and the first good one after (past corruption, black and grey, up to 5 s),
finds each on the DVD by picture within the mapped window (among frames
matching within a hair of the best, the one nearest the model's moment), and
sorts the DVD frames between the two matches into picture, disturbed, black,
grey and frame hold (a hold verified at full resolution: a held frame repeats
exactly, a static scene keeps its tape noise).

When the DV's gap holds flat frames -- a loss or a break -- the DVD showing
the loss too, or omitting it because its recorder stopped, is **on DVD**; a
DVD carrying ordinary pictures across the DV's gap is **DV only**. The anchors
also establish the alignment locally, overriding the drift model's check
there, and the offsets before and after the break are reported.

The anchors are found first, before any event is judged, and a point is added
to the model at each unambiguous anchor of a real break that it misses by more
than two frames -- at a break the offset steps, which points minutes apart
interpolate straight across (on one tape the model ran +0.7 s where the tape
had stepped to -0.3) -- so that a line or field event in the span of a break
is mapped by the step, not by the ramp, which its search window of six frames
would miss.

A uniquely matched defect that the DVD carries is another such local landmark;
if it differs from the model by more than two frames it contributes a proposed
point too. A line event on the picture's own edge is no landmark: the scene
filter has set it aside before judging, so its match, which can sit frames off
on something that looks the same frame after frame, proposes nothing.

`--alignment-out FILE` writes that anchored alignment, the points as
`blink_compare.sh` writes them: `secs` on the left file's timeline, `offset =
left - right`. The judge does not touch the archive copy, or the working one:
the points it proposes wait for a blink (`blink_align.py --proposals`), and
only a blink's save is installed.

The judge itself evaluates the model on the DV timeline (a point's DV time is
`secs - offset` when the DVD is the left file), which matters at a break where
the offset changes by a second.

The still for such an event is laid out from the anchors: the DV's last good
frame, its event frames and its first good frame over the DVD's last good
frame, the frames between and its first good frame, and its title maps every
frame of the gap on both transfers (a = like the picture before, b = like the
one after, X = like neither, k black, g grey, h held), because five sampled
tiles cannot show that good and bad frames alternate on both a frame out of
phase.

When a DV gap contains no flat frames, the frame-difference rule decides
whether it is corruption or footage the detector misread. The judge also
looks for each event frame on the DVD: thumbnails locate candidates, followed
by full-resolution comparisons.

The normal match limit allows at most 2% of pixels to differ by more than 40
luma levels. Matched good frames on either side provide a local baseline;
event frames may differ by half again as much, up to 6%.

For a blank event, matching pictures mean **same picture**, even if DVD luma
dips: a cut or a hand over the lens can darken both. A shared blank has flat
frames that do not produce a picture match. For corruption, the measured
signature remains decisive; the same corrupt frame in both transfers is
attributed to the tape.

A **band event** is a horizontal band whose frame-to-frame difference stood
out. The DVD is measured over the same window and number of bands as the DV,
using `run_signalstats_bands`. The flagged band and one either side are
checked, since the two pictures can sit a band apart.

The DVD's frame difference must reach at least 8, be 2.5 times the median of
the frame's other bands and 2.5 times its own level over the preceding 15
frames, then fall below half its peak over the following 15 frames.

That last test is what separates a defect from movement: a pan lifts a band
for as long as it lasts, a dropout is over and the band is quiet again.
Mirroring the DV side's own ratios put 0.023% of 35,250 band-frames of
ordinary DVD footage over the line, and 0.23% without the return test. A
whole-frame measure can dilute a narrow defect: in a synthetic example, a band
a tenth of the picture high measured 74.4 while the whole-frame difference was
only 10.7.

A DVD that shows nothing there is the verdict -- DV only. A band lifted on the
DVD as well is **not** the tape's damage confirmed, and is left inconclusive
with the measurement reported: this recomputes the same quantity on the same
footage, so a band high in both transfers is as consistent with the picture
moving as with the tape being damaged.

Of the fourteen band events on one tape measured this way, all fourteen read
as damage and all fourteen were motion -- a pan across a fence, a hand
crossing the lens; the return test was meant to separate them and does not,
because a brief pan falls back to baseline as surely as a dropout. Telling
those apart needs the two pictures compared, not this measure taken twice.

A line event is judged line by line: the DV's damaged rows, and three line
pairs either side (the two pictures can sit a few lines apart), are examined
on the DVD frames within `--search-frames` of the mapped moment for a line
pair whose fields disagree by at least `--dvd-line-floor` (8) and by
`--dvd-line-jump` (3) times both the frame's other lines and that line's own
level across the window.

The line reported is the strongest one that meets all three, if any does, and
only otherwise the one with the highest ratio: a faint line on a flat baseline
can out-ratio a strong line that passes, and must not hide it (the field rule
chooses the same way).

The confirmed glitch at 27:58 reads 53 on the DVD against a frame median of
15, and a hairline that reads 13 on the DV reads 9–14 there; the DVD's field
asymmetry is not used, because the B-frame smear carries part of the defect
into the frame before and damped that glitch to 1.6.

A moving edge can raise a line's window median enough to hide a real match.
For a DV event of up to six rows that fails the disparity rule, the judge
also looks for the fill left by a dropout compensator, within three frames
of the mapped moment.

The fill must copy the same field's line above over at least 48 pixels. Its
difference from that line must be at most one quarter of its difference from
the lines beside it, with the latter at least 30. The same-field lines above
and below must be quiet among their own neighbours: a pan combs many rows,
while a fill leaves one row out of place.

The 27:50 line of the 1998 tape -- 130 px of one line lost on the tape itself,
filled with the shadow line above in both transfers -- reads copy 3.0 against
140 beside on the DVD; ordinary footage produces such a run in a random search
box about 0.3% of the time.

Between a hairline and a whole damaged field there is a third shape the first
rule cannot see: damage a band wide, where no single line stands out of the
frame's other lines and the band is still too narrow to lift the frame's own
median.

For a DV event of 7 to 159 rows those rows are taken together on the DVD:
their median disparity must reach 8, be 2.5x the band's own level across the
window, and 2x its level two to three frames either side. That last test is
what makes the rule usable -- an object combing as it moves lifts its band for
as long as it moves, a dropout is gone by the next frame.

Without it, thresholds low enough to catch a confirmed band (2.7x its window
median) fired on 4.5% of random bands of ordinary footage; with it, 0.4%. The
confirmed band at 00:11:28 of the 1997-98 tape reads 10.0 together, 2.7x its
window and 2.6x the frames beside, where the strongest single line in it
reaches only 2.0x the frame's other lines.

A DVD line under the floor, or under twice either baseline, with no fill and
no band, is DV only; anything between is inconclusive, and the band
measurement is reported either way.

A line event whose damage is in colour rather than brightness (the detector
records which plane raised it) is looked at once more in colour, because none
of the above measures the chroma planes: the DVD's rows are compared against
the frame's own median colour, and must depart from it by at least 6, by 3x as
far as the rest of the picture does, and by 2x as far as the same rows do two
to three frames either side, over a frame within the search window.

That last test is what makes the rule mean anything: standing out of the frame
is what a coloured object does, so without it a red coat filling those rows
reads as damage -- 20 of 2,400 random bands of ordinary DVD footage (0.8%)
clear the first two tests, the worst of them at 5.1x the rest of the picture,
where none of the 2,400 clears all three (the highest local contrast in that
sample is 1.50).

It is the row band's rule in colour, and for the same reason. No confirmed
chroma dropout has been measured on a DVD yet, so the positive side of it
rests on the shape of the rule rather than on a known case.

Failing that test is **not** DV only but inconclusive: the DV is 4:1:1, where
each field carries its own colour, and the DVD 4:2:0, where the two fields
share it, so the DVD's encoding averages a one-field colour dropout away with
its undamaged neighbour and cannot be asked about it. What the DVD can still
carry is a disturbance deep enough to move that average -- a band of wrong
colour across both fields.

One tape's line events were 14 of 159 chroma-led; of the three of those the
colour rule was asked about, none showed anything on the DVD (0.7 to 1.4x the
rest of the picture), and the other eleven the grey rule had already
confirmed.

A field damaged across most of the frame lifts every DVD line, so no line
stands out of the frame; for a DV event spanning at least 160 rows, a DVD
frame within three of the mapped one whose line median reaches
`--dvd-whole-floor` (20) and twice the window's (fine texture such as a
chain-link fence holds every frame near 25) is on DVD. The same signature on
both sides: a two-row hairline is never matched to a whole-frame glitch of the
DVD's own playback nearby.

For a whole-frame event (spike, corrupt) the DVD's frame-to-frame difference
must reach `--dvd-ydif-floor` (20) and `--dvd-ydif-jump` (2.5) times the
window's median; a window that never reaches the floor, or whose peak is
within 1.5x its own activity (sparkling water, a pan), is DV only.

That ratio cannot separate a burst of corruption from motion in busy footage,
where the DVD's own median reaches 20-40 and the burst's peak only 1.6-2.4x
it: on the tapes it was tuned on, every unresolved whole-frame event was a
corruption burst stuck between the two thresholds. Such a burst has no flat
frames, so the signal-loss rule does not reach it either -- but one half of
the question that rule asks does apply, and the anchored walk has already
answered it.

Each transfer's frames across the event are sorted against its own good
pictures either side, so the two counts of disturbed frames are comparable,
and a DVD carrying ordinary pictures across frames the DV is disturbed over
cannot have read the disturbance off the tape: DV only.

The reverse does not follow, and it is worth being explicit about why, because
the counts look compelling. A frame counts as disturbed when it resembles the
good picture on neither side of the event -- which is what a pan past a
chain-link fence produces, in both transfers alike, as surely as corruption
does. Two of the bursts here are exactly that: the detector's own known false
alarms, both transfers showing the same ordinary footage.

So the two being disturbed together says the footage is hard, not that the
tape is damaged, and the counts are only reported. Telling those apart needs
the pictures themselves compared, which is what the same-picture test does --
once the comparison forgives the way two transfers of one frame fail to line
up.

The DVD's frame falls between two DV frames and its fields are resampled,
which shifts edges by about a pixel.

Compared pixel to pixel that reads as a difference over much of a textured
picture: across 57 frame pairs the anchored walk had matched -- the same frame
in both transfers, by construction -- the median differed over 5.3% of the
picture and the worst over 26%, against the 6% the test allows at most, so it
could only ever fire on dark or flat content, and every same-picture verdict
on the tapes it was tuned on was a blank.

Judging each pixel against the range the other frame holds over that pixel and
its eight neighbours, the worse of the two directions, forgives the shift and
keeps the picture: the same 57 pairs differ over 0.25% at the median and 0.4%
at the ninetieth, while frames a second apart still differ over 32%.

The tolerance is the size of the shift, so a defect thinner than a pixel, or
one matching its own neighbours, goes unseen -- no loss where the question is
whether a whole frame is the same picture, and line and field events are
judged by their own rules. With it the five bursts left over read as the same
pictures on both transfers, which two of them plainly are: a pan along a
chain-link fence and a person passing the lens.

```bash
python3 detect_dropouts.py capture.dv --lines --events-json events.json
python3 judge_dropouts.py --events events.json --stills stills/ \
    --alignment "/path/to/DVDs/<stem>_trimmed.annotations/alignment.json"
```

A full tape's line scan finds hundreds of events, most of them in dense
stretches where a damaged patch of tape throws a hairline every few frames, so
the judge decides each cluster (the detector's `--cluster-window`) by its
strongest event, and the action line says how many events the cluster holds
and its time span.

The review's decisions go back to the judge (`--decided`, from the ledger): a
decided event is judged on its own wherever it falls, and a cluster whose
decided event was acted on (splice, recapture, repair) has every event judged
on its own, since the review saw only its strongest.

`--all-events` judges every event instead (a DVD window each, so minutes
rather than seconds for a full tape) and adds a verdict per dense stretch from
the balance of its events: a **tape region** when two thirds or more of the
judged events are on the DVD, a **playback** stretch when two thirds or more
are DV only, **mixed** otherwise.

Damage fixed on the tape drops out at the same frames on both transfers; on
the two-hour tape above, that is what the dense stretches show.

Before any of that, a line event that is the picture's own horizontal detail
is set aside, with or without a DVD. A grille, a fence rail or a window frame
makes the same field disparity as a dropout when it moves between the two
fields, and the DVD then "confirms" it, because it shows the same picture.

Such an edge is also in the frames either side, at the flagged columns and
within a line of the flagged row, since an edge moves a line between the
fields. Two things are required there. First, a vertical gradient within a
field at least 1.25 times the flagged disparity, or that disparity staying at
0.4 or more of itself. Second, the flagged line's own pixels found in one of
those frames, on the same line or the next, to within half the disparity.

A dropout lands on flat picture as readily as on an edge, and is gone by the
next frame: its streak is not in the frames either side, even beside an edge
that is. The flagged row with the strongest disparity decides, unless another
flagged row looks like a dropout (gone from the frames either side, its pixels
not in them), which keeps the event: the detector can join a dropout and the
rail beside it into one span.

A cluster is then represented by its strongest event that is not the scene's
detail, and set aside only when every event in it is. A merged multi-frame
event is set aside only when every one of its frames is the scene's. The
judge's log lists every event set aside this way, with its measurements
(`Scene:`), and every event kept against the scene's evidence, with the frame
and line that kept it (`Kept:`).

That frame is always among the frames the stills show, and is the large pair.

After the verdicts comes an **Actions** list, one line per event, which is
the part meant to be acted on (`--worklist FILE` writes it as TSV):

- `minor` — a single-field event on the first lines of the picture, in the
  overscan a television does not show: invisible by construction whichever
  transfer has it. Size decides nothing else: a two-line flash in a still
  scene is seen and a strong hairline on siding in a pan is not, so every
  other single-field event keeps its `repair` or `recapture` and the
  review plan orders them by severity for the eye to settle.
- `repair` — an on-DVD single-field event of up to three frames, or a
  DV-only one that a donor capture is damaged on at the same frames: the
  DV frame(s), the damaged field and its rows, which are what a
  single-field fill needs (a run of frames is filled each from the
  nearest clean ones).
  A line event's rows are measured; a field event's are the hottest band's
  (measure the full extent with `detect_dropouts.py --field-dump` first;
  the damage can spill into the neighbouring bands).
- `recapture` — a DV-only event, with the `dv/dv_replace_frames.sh` command
  filled in except for the donor recapture. The action line and the still's
  banner say what is left if the recapture is damaged there too: the
  single-field fill a REPAIR would get (field and rows) for a one-field
  event of up to three frames, an edit for a whole-frame one. A SPLICE
  still's banner says the same for its donor.
- `inspect` — inconclusive or misaligned, with the `compare/dual_compare.sh
  --resume … --start …` command that opens the pair's own session three
  seconds before the event.
- `accept` — on-DVD whole-frame damage, or DV-only whole-frame damage a
  donor capture shares on the same frames: nothing a recapture can do; an
  edit could remove it.
- `dismiss` — same picture on both transfers: not a defect. Set aside by
  default -- counted, kept in the JSON, but no action line, still or
  worklist row, because the detector flagged the footage itself;
  `--include-same-picture` lists them.

Every line starts with the DV time and frame(s) and the DVD time.

`--worklist FILE` writes the review queue: one row per event, most severe
first (frames x rows x peak; a whole-frame event counts the full height) and
events on the top line of the picture last, whatever their numbers -- they sit
in the overscan, beyond what the DVD can confirm.

Each row carries the action, the verdict and an empty `review` column for the
human verdict (`confirmed-dv-only`, `confirmed-shared`, `normal-scene`,
`uncertain`), the DV and DVD times, the frames, rows and severity, the
command, and the still paths relative to the worklist's own directory, so the
results stay usable when the directory is moved.

The verdicts are prompts for that review, not findings: a whip pan the
detector called corruption and a dark scene it called blank both classify as
the DVD shows them, and only the stills settle what they are.

Every still starts with a banner naming the action in large type on a
colour of its own -- **RECAPTURE** red, **REPAIR** orange, **INSPECT**
yellow, **SPLICE** teal, **MINOR** green, **ACCEPT** blue, **DISMISS**
grey, **MISSED** purple for a hand-marked moment with nothing detected --
so a folder of stills can be read at a glance: teal, red, orange, yellow
and purple need a look. The word carries the
meaning, the colour only speeds it up.

With `--stills DIR` each event gets two labelled PNGs, named after the tape
(`<dv stem>_evNN_<type>_HHMMSS.png`), each headed by a title strip naming
the DV and DVD files, the event, its verdict, the measurements behind it
and what to look for:

- the whole frames: the event's worst frame enlarged, DV beside DVD, with
  red margin marks at the damaged rows. The worst frame is the event frame
  least like either surrounding good picture, so a long event's large tile
  does not accidentally show a clean interval between two damage bursts.

  Below it, a strip shows two frames before and after the event, with event
  frames marked `<` and the matching DVD moments beneath. Long events are
  sampled to five event frames; their numbers identify the gaps.

  Every such still is seven tiles wide whatever the strip holds (a shorter
  strip is centred; a sampled long event keeps one context frame each side),
  so all are the same shape and scale alike on a screen. The DVD row stays at
  the drift model's moment unless a picture proves it a frame or two off.

  A DV frame of the strip pins a move only where it finds the same picture on
  the DVD within six frames of the model: 0.98 or better at 64x48, clearly
  better than both DVD frames beside it (a match at the edge of the search
  proves nothing), and with no other frame in the search nearly as good (a
  repeated picture could be either).

  The row moves only when every frame that pins a move pins the same one, and
  the title says so; when they disagree the model stands. Frames that pin
  nothing decide nothing: a still shot looks the same a frame either way, and
  the DVD's own damage around an event matches no DV frame.

  Averaged over the strip, either would move the row onto clean frames from
  another moment, putting a clean DVD frame beside the DV's damaged one; and
  across a break the rows run from the last good frame to the first good one,
  each sampled at the same fractions of its own gap. Red marks at both margins
  of every tile sit beside the damaged rows. Tiles are `--tile-width` wide
  (540 by default: seven of them fill a 4K screen);
- `..._rows.png`, for a field or line event: the damaged rows and their
  surroundings magnified by the size of the damage (4x for a hairline, 1x for
  a band), DV frame above DVD frame for each moment, the damaged rows marked
  red at both margins.

  Under each event frame an amber band, framed and labelled "MEASUREMENT, not
  a picture", shows what changed in that frame's field disparity since the
  frame before -- every row against the mean of its two neighbours from the
  other field, less the same for the previous frame, amplified.

  The picture's own horizontal edges (a venetian blind, a fence rail) are in
  both frames and cancel; a hairline the playback's dropout compensator has
  filled with the line above is invisible in the picture away from edges but a
  bright line across the band, and the DVD's band at the same moment shows
  whether the tape carries it. Camera motion between the two frames shows too,
  as texture.

DV frames are read by frame number and DVD frames by absolute timestamp
(the nearest frame to the aligned instant), so the labels are exact.

On the same two-hour tape the line scan's 337 line events fall into 41
clusters at the 30 s window; judged one and all, 296 are on the DVD, 13 DV
only, 26 inconclusive and 12 misaligned (at recording starts). Every one of
the 19 dense stretches is a tape region -- the siding at 01:43-01:47 has 78 of
its 96 hairlines on the DVD at the same frames -- and of the isolated events
27 are on the DVD and 6 DV only.

So a recapture of this tape could at best remove a dozen one-field hairlines,
half of them on the top line of the picture. Of the same run's ten whole-frame
events, the three signal losses and the tape-end blank are on the DVD, one
corruption is on the DVD and four are inconclusive or misaligned (chain-link
fence, recording breaks), and one blank near the end is a dark scene the blank
detector grazed (DV only: the DVD shows the same dark picture, no dip).

### `view_dropout.sh`

Opens a short interval around a candidate or known event in mpv. It remains
useful for inspecting existing event lists even when the event was identified
manually rather than by the detector.

### `examine_bookmarks.py`

Reviews bookmark or glitch records, including the `glitches.tsv` files written
by `dv_annotate.sh`. This is useful for returning to known marked locations;
it does not perform automatic detection.

### `decision_record.py`

Keeps a review's decisions and checks later builds against them. A rebuild
carries each decision onto the item it finds again, which hides any change
in what that item now proposes, so the decisions are written out once to a
record of their own:

```bash
decision_record.py snapshot --root TREE --out RECORD.tsv
decision_record.py compare --record RECORD.tsv --root TREE [--report FILE]
decision_record.py restore --record RECORD.tsv --root TREE
```

`restore` adds a record's decisions to the tree's `review_decisions.tsv`
where neither the plans nor the ledger already decide that event. The next
`--write-plans` or build carries them to their events.

`snapshot` reads the tree's two plans and `confirmed_defects.tsv` and
nothing else. The record must be outside the tree. Each row holds the item,
the marks and note decided, and the proposal, verdict and stills it was
decided on. `compare` matches each recorded decision to a finding of the
build: the same item, then the same kind starting within two frames, then
overlapping frames. It reports:

- decided items whose proposal changed, saying whether the new proposal
  agrees with the decision;
- items with the same proposal and a changed verdict;
- decided items the build does not find, with any finding of another kind
  on the same frames;
- new findings that propose something and have no recorded decision, with a
  count per tape;
- for completeness, the unchanged items whose decision overrode the
  proposal.

The report is `DECISION_CHECK.md` in the tree. `compare` exits 1 when there
is anything to look at and 2 when the check could not be made.
`examples/build_hi8_dropout_findings.sh` runs it at the end of every build
when its `DECISION_RECORD` setting names a record.

### `frame_access.py`

Frame reading and still drawing shared by `judge_dropouts.py` and
`build_dropout_findings.py`; not run on its own. Raw DV frames are
decoded a block at a time and kept, since each DV frame decodes the same
alone or among its neighbours. A DVD window is decoded once, and the frames
the tools select by timestamp are taken from it. A repeated read-only decode
is answered from memory. Each still's tiles are drawn in one ffmpeg run per
source, and the still is assembled in one more. The memory these keep is
bounded, so a long tape does not exhaust it.

An MPEG seek drops every frame before the next I-frame it can decode from, so
a read that seeks just before the wanted moment can return a frame up to a GOP
late. Every DVD read is therefore decoded from one seek point fixed by the
moment alone: the last point on a 2 s grid at least 1.5 s earlier. A frame is
accepted only when a frame before it was decoded too, so nothing was skipped;
otherwise the seek steps back.

The frame a read returns is the one a decode of the whole file gives at that
timestamp, whatever was read before.

A read whose ffmpeg or ffprobe exits non-zero raises, and what it wrote is
neither used nor kept. The judge counts every such read as well, so a
failure caught on the way still counts. An event whose reads failed is
inconclusive and saved as not measured, so the next run measures it again.
A break analysis whose reads failed adds no anchor and no recording break.
A still whose frames cannot be read is left out, and the next run draws it.

## Limits of detection

Blank/flash thresholds, adjacent-frame differences, sustained-difference runs,
spatial row bands, and blockiness/edge measures can all react to normal video
content. Review candidates against the pictures before deciding on a repair.

Processing an enhanced copy can make defects easier to see, but deinterlacing,
upscaling, filtering, and interpolation can also change the measured statistics.

For that reason, event counts should not be treated as a quality score and the
absence of detected events does not establish that a capture is clean.
