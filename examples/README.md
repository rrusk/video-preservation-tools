# Examples

Working scripts that show how to drive this repository's tools, written to be
copied and edited rather than used as-is.

Everything here encodes knowledge about a particular collection — how its
captures are named, what equipment they came from, where finished work is
filed. That knowledge is real and worth writing down, but it does not belong
inside the tools, which have to stay correct for captures named and filed by
anyone. So it lives here, in one obvious place, where it can be read and
adapted.

| Script | What it shows |
|---|---|
| `enhance_hi8_tape.sh` | Encoding one Hi8 capture with the collection's fixed distribution settings: the `batch_enhance_video.sh` command itself, with nothing decided at run time |
| `enhance_tape_distribution.sh` | Driving `batch_enhance_video.sh` for a whole collection: source type and mask from the filename, and skipping captures whose finished copy already exists wherever it was filed |
| `build_hi8_dropout_findings.sh` | Building dropout findings from a collection's capture, DVD and donor mappings. Lists exclusions before starting; `--dry-run` shows the plan. Settings live in `build_hi8_dropout_findings_settings_wrapper.sh` (uncommitted). |

## enhance_hi8_tape.sh

The command this collection uses for one Hi8 tape, and nothing more:

```console
$ examples/enhance_hi8_tape.sh --dry-run /archive/Hi8/hi8_tape1_repaired.dv
  ~/git/video-preservation-tools/video_processing/batch_enhance_video.sh --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --mask 8 --settings-in-name /archive/Hi8/hi8_tape1_repaired.dv
Dry run: nothing started.
```

Without `--dry-run` it runs that command. It goes through the batch, not
`enhance_video.sh`, because the batch is what adds the chapters: every mark in
`<stem>.annotations/chapters.txt` becomes a keyframe and is embedded. The
preflight summary waits for confirmation (`--yes` skips that, for unattended
use), and the batch makes its own run directory (one folder per processing
job; see [output layout](../docs/output-layout.md))
`~/VideoPreservation/non-ai/<timestamp>_enhance-batch-hi8/` and writes
`videos/<stem>_hi8dv_60fps_crf23_mask8_<timestamp>.mp4` there with the settings
recorded in `run.json`. Answering
`n` removes that run directory again; nothing is left behind. `--no-chapters`
is for a capture with no list. To adapt it, edit the `SETTINGS` block.

## enhance_tape_distribution.sh

`batch_enhance_video.sh` takes one `--source-type` and `--mask` for every file
it is given, infers nothing from filenames, and skips only work completed in
its own run directory. All three are right for a general tool, and all three
are what a collection has to supply around it:

- **Which profile and mask a capture needs** depends on the signal path it
  came through, and no probe of the file can tell. A Hi8 tape played through a
  Digital8 camcorder is `dvvideo` in every respect ffprobe can see, identical
  to the camcorder's own digital recording, yet the two need opposite masks:
  the analog transfer carries head-switching noise along the bottom edge, the
  digital recording has real picture there. The naming convention is how that
  was written down at capture time, so the wrapper reads it from the name and
  refuses a name it does not recognise.
- **Where finished copies live** is not one place. The batch writes each copy
  into `~/VideoPreservation/non-ai/<run-id>/videos/`, and this collection then
  **files** it: moves the copy out of the run into `enhanced/non-ai/` beside
  the capture, with the rest of the run in `run_logs/<run-id>/` beneath it.
  That layout is this collection's choice; the tools require none. A filed
  copy no longer sits beside its run's `run.json`, so the wrapper asks for
  the name that keeps the settings:
  `<stem>_hi8dv_60fps_crf23_mask8_<timestamp>.mp4`.

  It checks run directories
  -- under `non-ai/` and under any `--completed-dir` -- by their `run.json`
  settings and video list, and filing directories by that name. So the same
  command can be rerun after adding or repairing a tape and only the new work
  is started.

- **Which captures are current** cannot be read from a name either: a tape may
  have an earlier capture or a repair donor beside its main recording. With no
  capture named, the wrapper takes `DEFAULT_SOURCES` from
  `enhance_tape_distribution_settings_wrapper.sh` beside it, which is not
  committed, so the whole job is one command with nothing to name.

```console
$ examples/enhance_tape_distribution.sh --dry-run
Policy:  hi8dv profile, mask 8, 1x, 60fps, CRF 23, aac -> .mp4
Videos:  ~/VideoPreservation/non-ai/<run-id>/videos/
Looking in 3 run directories under ~/VideoPreservation/non-ai, plus enhanced/non-ai/ beside each capture

[DONE]    hi8_tape2_repaired.dv
          /archive/Hi8/enhanced/non-ai/hi8_tape2_repaired_hi8dv_60fps_crf23_mask8_20261104_002803.mp4
[PENDING] hi8_tape1_repaired.dv

1 of 2 pending.

Command:
  ~/git/video-preservation-tools/video_processing/batch_enhance_video.sh --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac --mask 8 --settings-in-name /archive/Hi8/hi8_tape1_repaired.dv

Dry run: nothing started.
```

A batch run counts as done once it has finished. Until then its captures show
as pending, and running the same captures again continues that run: the batch
skips the tapes it completed, finishes any copy still waiting for chapters, and
checks an `.unverified` encode again instead of making it again.

Every capture needs its `<stem>.annotations/chapters.txt`: the batch forces a
keyframe at each mark and embeds the chapters, and stops before its first
encode if a list is missing. `--no-chapters` is passed on to it for captures
that have none.

A copy already filed counts as done unless an unfinished run still holds that
file, so a run whose `--output-dir` is the filing folder cannot pass off a
copy still waiting for its chapters.

A repaired capture has its own stem, so it is pending until its own copy
exists; retiring the superseded copy is a separate decision, as is what to do
with superseded captures the collection keeps beside their replacements (a
pre-trim original, a repair donor). Named on the command line those show as
pending too, because the wrapper cannot know they are superseded;
`DEFAULT_SOURCES` is where the current set is written down.

Without `--dry-run` the command runs; `--yes` makes it unattended and
`--force` re-encodes a capture whose copy exists. The output goes where the
layout puts it: one run under `~/VideoPreservation/non-ai`
(`VIDEO_PRESERVATION_ROOT` overrides the root) for the whole batch, the videos
in its `videos/`, a log per capture in `logs/`, and `run.json` naming every
output. `--output-dir` is passed through for the cases the batch documents, and
the run then records those videos as external references.

To adapt it, edit the `SETTINGS` block, the `case` statement in `classify()` and
the settings file. Nothing else is collection-specific.
