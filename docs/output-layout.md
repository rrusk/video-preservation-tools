# Where the tools put their output

Capture scripts and tools that create processing runs use `~/VideoPreservation`
by default. Set `VIDEO_PRESERVATION_ROOT` to use another location for those
tools. The folder, or any folder in it, may be a symbolic link to another disk.
Some tools instead write beside their input or edit the file you name; those
exceptions are listed below.

This folder is the **preservation root**: the base location for generated
captures and processing results. It is separate from the **repository root**,
the directory containing these scripts. `<run-id>` in a path means the name
of one processing job's folder.

```text
~/VideoPreservation/
├── captures/      new captures
├── non-ai/        one folder per processing run, and some viewing sessions
├── comparisons/   saved dual_compare.sh sessions
└── tmp/           optional manually staged inputs; clean up after use
```

`tmp/` can hold inputs prepared outside a processing run, such as a DV link
and converted chapters for the
[chapter staging workaround](../chapters/README.md#stage-an-existing-chapter-list-for-encoding).
The batch does not automatically remove those inputs. Keep them for any
retry or resume, then remove the job's staging folder after successful
processing and review. Generated videos and run records live in `non-ai/`,
separately from these temporary inputs.

Your recordings can be anywhere; no import or relocation is required. What a
tool learns about a recording -- chapter marks, glitch marks, the alignment
of two copies -- is kept beside it, in
`<name>.annotations/` next to `<name>.dv` or `<name>.mpg`.

An AI pipeline installed separately may keep its own runs in `ai/` under the
same folder. Nothing in this repository reads or writes there.
`non-ai/` holds the FFmpeg-based processing jobs from this repository; you do
not need an AI pipeline to use it.

## Results beside the input

These tools do not create a processing run, and `VIDEO_PRESERVATION_ROOT`
does not redirect their output:

| Tool | Default result |
|---|---|
| `video_processing/encode_distribution_copy.sh` | `<stem>_crf20.mp4` beside the source at default CRF 20; an optional output filename chooses another destination |
| `video_processing/convert_aac.sh` | `<stem>_aac.<extension>` beside the source |
| `lossless_remux.sh` | `<stem>.mp4` beside the source MKV |

These commands keep the input and refuse an existing destination. More
specialized tools describe their output names and options in `--help`.
Annotation files belong beside the video: for example, chapters for
`video.mp4` live in `video.annotations/`.

`dvd_preservation/dvd_extract.sh` is a mixed case: it creates a run for its
records, but an ISO's extracted MPG defaults to beside the ISO. For a mounted
DVD, it defaults to the run's `videos/` folder. `-o DIR` selects another
directory; the run records that external destination.

## Files edited or renamed

| Tool | What changes |
|---|---|
| `chapters/chapters.sh apply` or an accepted viewer edit | Updates the named video without re-encoding: MKV metadata in place, MP4 by remuxing and replacing the file |
| `video_processing/fix_sar.py` | Corrects aspect-ratio metadata in the named video when a correction is needed |
| `dv/dv_trim.sh` | Usually renames the input to `<stem>_original_<timestamp>.<extension>` and puts the trimmed video at the input path; certain capture filenames instead receive a separate trimmed file. It prints the paths and writes discarded head/tail previews and a trim record beside the video |

Keep the untouched capture and log separately from working copies. Read the
tool's resolved paths before accepting an edit, and keep annotation folders
with their videos when copying or backing them up.

## Captures

The FireWire capture scripts write to `captures/`, or to the root given with
`-o`. The Hauppauge script uses `--output-dir` for its capture root.
Each capture is a folder holding the captured files and the capture log, named
by the capture script; see [`capture/digital8/`](../capture/digital8/README.md).

## Processing runs

`enhance_video.sh`, the daily-video producers, and the processing batch tools
create a run: one folder in `non-ai/`, named `<YYYYMMDD-HHMMSS>_<label>`
when it starts. The standalone conversions listed above do not use this layout.

```text
non-ai/20260909-143000_avchd-batch/
├── run.json      what ran: the command, sources, settings and outputs
├── run.md        the same, readable
├── run.log       everything the run printed
├── videos/       the videos it made
├── artifacts/    reports, contact sheets and other results
├── logs/         one folder of logs per source
├── state/        recovery records needed by unfinished processing
└── work/         temporary files
```

A folder appears only when something is written to it.

The tape enhancement batch records each completed video's source and output
path in `run.json` and `run.md`, then removes that source's temporary state
files. It removes `state/` when empty. An interrupted batch retains recovery
records only where still needed; completed sources are skipped using the
manifest when the batch resumes. An older run's `.output` completion markers
are migrated into the manifest and removed when that run is resumed. A
`.encoded` file is not a completion marker: it marks a video that is encoded
but still waiting for its chapters, and a resumed batch adds them without
encoding again. Other tools may retain state records that also hold useful
processing history.

By default, `enhance_video.sh` names a video from its source stem, such as
`videos/capture.mp4`, and records the settings in `run.json` and `run.md`.
Use `--settings-in-name` to include processing settings in the video filename;
the [viewing-copy examples](../video_processing/README.md#keep-settings-in-the-filename)
show the resulting names. The batch enhancement tool accepts the same option.

- **One batch, one run.** A batch writes everything into its own run, however
  many sources it processes.
- **Resuming.** Run an interrupted batch (`batch_enhance_video.sh`,
  `batch_denoise_dvd_mpg.sh`, `build_daily_distributions.sh`) again with the
  same settings and it continues in its earlier run. A finished run is not
  reused.
- **Choosing the folder.** The batch tools in
  [`video_processing/`](../video_processing/README.md) accept `--run-id NAME`
  (the folder `non-ai/NAME/`) and `--run-dir PATH` (that exact folder).
- **Nothing to keep.** An encode you decline at its confirmation prompt, before
  any work starts, leaves no run behind.
- **Copying a run.** Copy its folder. Files a tool was told to write elsewhere
  are listed in `run.json` but not inside the folder, so copy those as well.

## Viewing and comparison sessions

`compare/dual_compare.sh` keeps a saved session in
`comparisons/compare_<left>_vs_<right>/`, or under the folder given with
`--compare-dir`:

| File | Holds |
|---|---|
| `alignment.json` | The offset between the two videos, with every calibration point |
| `alignment_source.json` | Where that alignment was copied from, when it was |
| `alignment.json.prev` | The alignment a newer copy replaced |
| `resume.json` | Where playback stopped |
| `mpv_dual.log` | Player errors, if there were any; every event too with `--debug` |

With `--aligned`, nothing is saved unless you choose to when the comparison
ends. `--no-save` never saves. Resume a session with `--resume DIR`.

`dv/dv_annotate.sh` makes each session a run in `non-ai/`, with its files in
the run's `artifacts/`. With `--compare-dir DIR` it uses a fixed folder
instead: `DIR/compare_<left>_vs_<right>/` for two videos, `DIR/annotate_<name>/`
for one DV. `compare/blink_survey.sh` writes a `survey_*` folder in `non-ai/`.

### Alignment kept beside the media

A pair's checked alignment can be kept beside the media, in either video's
`<name>.annotations/alignment.json`. Comparison sessions start from a copy of
it and never write to it. A session alignment that records a different file
size from either video's current size is set aside as `alignment.json.prev`:
a trimmed or rebuilt file has a different timeline.

An enhanced copy has no alignment of its own. A session that uses one starts
from its source's alignment, moved onto the copy's timeline by measuring where
the copy's pictures sit on its source. Those measurements are cached in
`~/.cache/video-preservation-tools/derivative-timelines/` (or under
`$XDG_CACHE_HOME`) and are safe to delete.
