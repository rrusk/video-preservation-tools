# Dropout tools

These tools look for dropouts and other picture damage in a DV capture, show
you each one to decide what to do about it, and repair the frames you choose.

Automatic detection is a help, not a verdict. Scene changes, motion, dark and
bright scenes and tape noise all trip a detector, so it flags many moments
that are not defects, and it misses some that are. Watching the capture is
still the surest check: [`dv/dv_annotate.sh`](../../../dv/dv_annotate.sh)
plays it while you mark the glitches you see, and those marks can be added
to the findings below.

## Choose comparison evidence before scanning

If you have a [second capture of the tape](#with-a-second-capture-of-the-same-tape),
include `--donor second.dv` in the scan command. If you have a
[DVD transfer](#with-a-dvd-transfer-of-the-same-tape), create and check its
alignment first, then include `--alignment /path/to/alignment.json`.
These comparisons are optional, but make them available before deciding
what to repair. With neither, follow the single-capture steps below.
If you add evidence later, rebuild the findings and review the decisions
before repairing; the saved scan can be reused.

## Find and decide the damage in one capture

Run these from the top of the repository.

1. Scan the capture and build its findings:

   ```bash
   python3 capture/QualityChecks/Dropouts/build_dropout_findings.py --dv capture.dv --scan
   ```

   To include the glitches you marked with `dv_annotate.sh`, add
   `--marks capture.annotations/glitches.tsv`. The findings, with a still of
   each event, go in `~/VideoPreservation/dropout_detections/capture/`. A long
   tape takes a while to scan; the scan is kept, so building again is quick.
   The whole `dropout_detections/` folder, one such folder per capture with
   the plans beside them, is called the **findings tree**.

   To keep the findings somewhere else, add `--root DIR` here and to every
   command below, and give the same folder as `--findings DIR` in the repair
   steps.

2. Open the decision page in your browser:

   ```bash
   python3 capture/QualityChecks/Dropouts/decide_dropouts_gui.py
   ```

   For each still, tick **repair** to mend the frames, **recapture** to play
   that part of the tape again, **splice** to take the moment from another
   capture, or **ignore**. Moving on without ticking anything records
   **ignore**. The decisions are saved in `REVIEW_PLAN.md` in the findings
   folder as you go.

3. Repair the frames you ticked **repair**: follow the
   [DV repair steps](../../../dv/REPAIR.md), giving your findings folder as
   `--findings DIR` if it is not the default. A repair fills each damaged row
   from the frames around it, so it needs nothing but the capture.

With one capture, the tools cannot tell whether a defect is on the tape or
came from that playback, so each finding's verdict is "not compared" and a
recapture is offered with its outcome unknown.

## With a second capture of the same tape

A second capture -- the same tape played again, on the same machine or
another -- shows which defects are on the tape. Give it as a **donor**: the
capture each event is looked for in, and the one a splice takes clean frames
from:

```bash
python3 capture/QualityChecks/Dropouts/build_dropout_findings.py --dv capture.dv --scan --donor second.dv
```

An event the donor shows clean becomes a splice from it; one on the same
frames in both is the tape's. Build each capture with the other as its donor
to compare them both ways. To compare two captures moment by moment by eye
instead, use `compare_capture_units.py`.

## With a DVD transfer of the same tape

An older DVD made from the tape works as a second opinion too. The two do
not start at the same moment, and the gap between them drifts along the
tape, so the tools need their **alignment**: which DVD moment shows which DV
moment. Give that alignment, from a
[`dual_compare.sh`](../../../compare/dual_compare.sh) or `dv_annotate.sh`
session, with `--alignment alignment.json`.

Each event is then also judged against the DVD: on the tape, in that
playback alone, or part of the footage.
Whether a verdict is right can depend on the alignment, so the tools ask you
to check it at the moments that matter with `blink_align.py`, which shows
the two transfers frame by frame.

### Blink, survey and walk

A **blink comparison** alternates frames from the DV and DVD so you can check
that they show the same moment. A **survey** selects checks across the tape;
a **walk** presents the selected blinks one after another in the browser.

The **working alignment** is the findings tree's own copy of the DV/DVD
alignment, in its `alignment/` folder. Only a blink's save changes it, and a
rebuild uses it to judge events again.
The **archived alignment** is the checked copy kept beside the media in
`<stem>.annotations/alignment.json`. See the
[technical background](BACKGROUND.md#working-and-archived-alignments) for
how the two copies are used.

## The tools

| Tool | What it does |
|---|---|
| [`build_dropout_findings.py`](build_dropout_findings.py) | Scans a capture, judges each event, draws its stills and writes the findings; `--write-plans` rewrites `REVIEW_PLAN.md` and `RECAPTURE_PLAN.md` without opening the page; `--copy-alignments` copies corrected DV/DVD alignments beside each DVD, keeping the old copies |
| [`decide_dropouts_gui.py`](decide_dropouts_gui.py) | The decision page: writes both plans, then records each decision as you make it |
| [`preview_repairs.py`](preview_repairs.py) | Shows each repair before it is made, and lets you mark damage the scan missed |
| [`apply_repairs.py`](apply_repairs.py) | Applies the accepted repairs to a copy of the DV and checks it |
| [`review_repairs.py`](review_repairs.py) | Shows each repaired place, as captured beside repaired |
| [`dv_repair_view.py`](dv_repair_view.py) | Lists and shows every repair recorded beside the captures; needs only Python with tkinter, and FFmpeg |
| [`dv_repair_toggle.py`](dv_repair_toggle.py) | Switches a repaired DV between its repairs and the frames as captured |
| [`compare_capture_units.py`](compare_capture_units.py) | Compares two captures of a tape by eye, moment by moment |
| [`judge_dropouts.py`](judge_dropouts.py) | Judges events against a DVD transfer, or the capture alone (the builder runs it) |
| [`blink_align.py`](blink_align.py) | Checks and corrects a DV/DVD alignment by blink comparison |

[`examples/build_hi8_dropout_findings.sh`](../../../examples/build_hi8_dropout_findings.sh)
shows how one collection drives the builder over many tapes, with donors and
DVD transfers.

## More detail

The [technical background](BACKGROUND.md) explains how events are judged, the
files a findings tree keeps and how decisions survive a rebuild, alignment
against a DVD, and the detector's thresholds.
