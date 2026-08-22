# DV tools

DV is the digital video format used by MiniDV and Digital8. A raw `.dv` file
stores its frames directly; an AVI container can hold the same DV data inside
a different file structure. See [video terms](../docs/video-terms.md) for
codec, container, field rate, timestamps and the report abbreviations below.

Tools for raw DV and DV-in-AVI captures: converting them, checking them against
their source, cutting them, repairing individual frames, and marking them up for
the chapter workflow.

The current [capture scripts](../capture/digital8/README.md) write raw `.dv`
files, ready for these tools. An older capture may hold the same DV bitstream
inside an AVI container; only those captures need `avi_to_dv.sh` to unwrap
them without re-encoding.

Conversion, trimming, splitting, and frame replacement all preserve the DV
bitstream -- frames are copied byte for byte, never re-encoded. The one
exception is `render_dropped_frames.py --clips`, which encodes short H.264
review clips: disposable evidence for looking at a dropout, not preservation
output.

## From capture to chapters

```text
capture/digital8/capture_tape.sh     capture directly to raw .dv
        ↓
dv/audit_dv_frames.py                inspect frame-counter breaks
dv/audit_dv_audio.sh                 inspect audio stream layout
        ↓
dv/extract_boundary_frames.sh        find the exact cut frames
        ↓
dv/dv_trim.sh                        remove the head and tail
        ↓
dv/audit_dv_frames.py                inspect frame-counter breaks again
        ↓
dv/dv_annotate.sh                    mark glitches and chapters on the DV timeline,
                                     into <stem>.annotations/ beside the capture
        ↓
chapters/chapters.sh viewer-edit     review and refine those marks
chapters/chapters.sh text-edit       (still editing the sidecar, not the DV)
        ↓
video_processing/batch_enhance_video.sh   encode, force chapter keyframes and embed
```

Choose the source type and output settings in the
[batch enhancement guide](../video_processing/README.md#batch-enhancing-tape-captures).
For an enhanced MKV or MP4 you already have, `chapters/chapters.sh apply`
adds the marks without encoding again, but cannot add chapter keyframes.

Trimming is optional: inspect the boundaries first and keep the untouched
capture and its log. `dv_trim.sh` reports its output and original paths; it
can rename the original and put the trimmed video at the input path. See
[files edited or renamed](../docs/output-layout.md#files-edited-or-renamed).

For an older DV-in-AVI capture, start with `avi_to_dv.sh`, then
`audit_dv_conversion.sh` to compare frame counts and `verify_dv_against_avi.py`
to compare the picture and audio. These AVI-specific steps are unnecessary
for a new raw DV capture. Keep the source AVI until any decision about
retiring a duplicate has been checked separately.

Chapters are never written into raw DV: `chapters.sh apply` targets MKV and MP4
only. Everything up to the enhancement step edits the `.annotations` sidecar
beside the capture, which is what survives to be applied to any derivative made
from it later.

`dv_replace_frames.sh` sits outside that path: it is used when an audit finds
damaged frames that a short recapture can supply.

The file modification time (mtime) can help track when a tape was digitised.
`avi_to_dv.sh`, `dv_trim.sh` and `dv_split.sh` preserve the source file's mtime
on their outputs, so trimming, splitting or unwrapping does not replace it
with the processing date.

## Repair a DV file

Use the [step-by-step repair guide](REPAIR.md) to apply accepted preview repairs
or replace damaged frames from a clean recapture.

## Which tool should I use?

The tables cover raw DV captures and older DV-in-AVI files.
[What the checks do](#what-the-checks-do) below says more about each check.

### Getting a capture into shape

| To | Use |
|---|---|
| Unwrap a capture AVI to raw DV, without re-encoding | [`avi_to_dv.sh`](avi_to_dv.sh) |
| Compare the raw DV's frame count with the AVI's | [`audit_dv_conversion.sh`](audit_dv_conversion.sh) |
| Find the exact frame to cut at | [`extract_boundary_frames.sh`](extract_boundary_frames.sh) |
| Cut the head or tail off, frame-exact and lossless | [`dv_trim.sh`](dv_trim.sh) |
| Split one capture into two | [`dv_split.sh`](dv_split.sh) |
| Find where frames are not consecutive, with nothing to compare against | [`audit_dv_frames.py`](audit_dv_frames.py) |
| Confirm the DVs cut from an AVI hold all its picture and sound, before deleting the AVI | [`verify_dv_against_avi.py`](verify_dv_against_avi.py) |

### Watching and marking

| To | Use |
|---|---|
| Watch a DV with each field's moment of motion shown as a full picture (field-rate deinterlacing) | [`dv_play.sh`](dv_play.sh) |
| Mark glitches and chapters while watching, alone or beside another copy of the tape | [`dv_annotate.sh`](dv_annotate.sh); see also the [chapters guide](../chapters/README.md) |

### Lost frames

| To | Use |
|---|---|
| Check a trimmed or split DV still lines up with its capture | [`check_capture_alignment.py`](check_capture_alignment.py) ([below](#checking-a-trimmed-dv-against-its-capture)) |
| Compare a derived DV's picture and sound with the capture it came from | [`compare_dv_content.py`](compare_dv_content.py) ([below](#compare-decoded-dv-content-across-known-gaps)) |
| See what each dropped frame looks like | [`render_dropped_frames.py`](render_dropped_frames.py) ([below](#render-the-dropped-frame-evidence)) |

### Sound

| To | Use |
|---|---|
| Check a capture's audio streams, and how far a separate audio track would drift | [`audit_dv_audio.sh`](audit_dv_audio.sh) |
| Measure where the sound sits in a viewing copy against the DV | [`measure_av_sync.py`](measure_av_sync.py) |
| Test how a player handles a copy's timestamps | [`make_av_sync_probe.py`](make_av_sync_probe.py) |

### Repairing frames

| To | Use |
|---|---|
| Mend the dropouts a scan finds | the [dropout tools](../capture/QualityChecks/Dropouts/README.md), then the [repair steps](REPAIR.md) |
| Replace damaged frames from a clean recapture | [`dv_replace_frames.sh`](dv_replace_frames.sh) |
| Replace an exact frame range you already know | [`dv_replace_frames.py`](dv_replace_frames.py); the wrapper above is the usual way in |

### What the checks do

- `audit_dv_conversion.sh` compares the frame count of each AVI and its `.dv`,
  with the capture logs as an optional third count. Equal counts alone do not
  prove that individual frames match; use `verify_dv_against_avi.py` for that.
  The audit only reports.
- `extract_boundary_frames.sh` writes a window of frames as PNGs, each with its
  exact timestamp burned in, and prints the same values as a table. mpv's
  on-screen time is a couple of frames loose; this is exact, and `dv_trim.sh`
  takes its values.
- `dv_trim.sh` always writes the discarded head and tail as
  `_trim_preview_start` and `_trim_preview_end` files: the only record of what
  left the capture.
- `audit_dv_frames.py` reads the frame counter the camcorder puts in every
  video block, so a frame lost after capture leaves a visible step. A step is a
  place to look: FFmpeg's DV muxer drops single frames at regular spacing, and
  tape damage or a FireWire transfer skips frames too. DV with no counter is
  reported as not checked.
- `verify_dv_against_avi.py` compares every frame's picture and embedded audio,
  DIF block by block, with the AVI's own packets, finding a trimmed or split DV
  in the AVI by itself. Every AVI frame no DV holds, such as a trimmed head or
  tail, is named, and fails the check unless `--accept-uncovered`. It ignores
  the subcode and VAUX the DV muxer regenerates, and `--allow-frames` accepts a
  documented repair. It only reads.
- `audit_dv_audio.sh` flags missing, multiple or non-48 kHz audio streams from
  the metadata; it does not certify the bitstream. `--drift` reads each file's
  AAUX packs and reports how far its audio would drift from the picture as one
  continuous track (a DV2 AVI's PCM track, or an audio export). The audio
  inside the DV does not drift.
- `measure_av_sync.py` seeks to repeatable windows of decoded sound, recovers
  each frame's own timestamp, rejects silence and ambiguous matches, and can
  match moving pictures too. An AAC sample-count control tells missing encoder
  priming from a deliberate timestamp shift. It only reads.
- `make_av_sync_probe.py` makes flash-and-chirp test files with a copy's exact
  audio and picture timestamps, plus a control with a constant clock and the
  same encoded data. Measuring what a player actually shows needs an external
  recording of its screen and speaker.
- `dv_replace_frames.sh` locates the glitch, aligns the donor and runs
  `dv_replace_frames.py`. `--mode video-only` keeps the original audio and
  timecode; `full-frame` replaces everything.

## Checking a trimmed DV against its capture

`check_capture_alignment.py` confirms that a trimmed or split DV is still a
contiguous run of its capture's frames. These notes explain what its verdicts
prove, and cover the tools that render and compare what it finds.

### What a "stable" verdict means

A trimmed DV should be a contiguous run of its capture's frames, so the mapping
from DV frame to AVI frame should be one fixed offset throughout. When that
offset changes, frames were added or removed inside the file and every chapter
mark after the change is displaced.

The default two-point check measures the offset near each end. That bounds
**net** displacement, which is what moves chapter marks, and it is the right
screen for chapter risk. It is **not** frame-integrity certification: equal
numbers of drops and duplications between the two checkpoints cancel out and
are invisible to it.

`--checkpoints N` narrows the windows where such a cancellation could hide,
and `--full` bisects those windows to name the transitions it can find — but
bisection never subdivides an interval whose endpoints share an offset, so it
has the same blind spot.

`--exhaustive` compares every frame in one sequential pass over both files,
distinguishing capture frames absent from the DV, frames the DV repeats,
frames whose picture differs from the capture at the same position — a dropout
repaired in place, which is a substitution rather than a timeline change — and
the head and tail trims, which are expected and are not counted as loss.

Because it streams the capture from the beginning and never seeks, it is also
the only mode usable on a file whose seeking is unreliable.

Even `--exhaustive` does not certify frame identity. Matching is by picture
block, since conversion rewrites the audio and metadata blocks on every tape.
Inside a run of visually identical frames — a static shot, a freeze, black —
dropping one and repeating another leaves both the hash sequence and the frame
count unchanged. Nor is it only neighbours that matter: two separated
occurrences of the same picture, or a repeated multi-frame sequence, leave the
walk equally unable to say which frame it matched.

The scan therefore measures whether every capture frame is uniquely identified
by its picture across the whole file, and reports `certified complete` or
`certified limited: N picture(s) recur across M capture frame(s)`. A scan that
could not locate every DV frame reports no certification at all, because it
has established nothing to scope.

Matching uses the picture DIF blocks alone. Conversion from AVI rewrites the
audio and metadata blocks on every tape observed, including tapes with no frame
loss, so whole-frame hashes never match. That difference is universal and is
therefore evidence of nothing by itself — it does not identify an affected
tape, and neither does the presence or absence of `trim_record.json`. A
changing offset is the only discriminator currently supported by evidence.

### Render the dropped-frame evidence

An exhaustive JSON report can be turned into material that is practical to
inspect. `dv/render_dropped_frames.py` renders one ordered PNG sequence per
video, marking each absent frame in red and including surrounding context. With
`--clips`, it also creates aligned `*_WORKING.mp4` and `*_COMPLETE.mp4` clips
with audio so the picture and sound around each gap can be reviewed together.

The absent picture must come from either the capture AVI named in the report or
a verified-complete raw DV supplied with `--reference`. A raw DV reference is
faster because frame access is an exact byte offset. If that reference is
trimmed, `--reference-start` is its first capture-frame number:

```bash
python3 dv/render_dropped_frames.py exhaustive_tape.json \
    --reference complete_tape.dv --reference-start 200 \
    --clips --output-dir dropped_frames

compare/review_dropped_frame_clips.sh dropped_frames/tape
```

The renderer verifies the reference alignment and refuses to publish evidence
when the absent frame cannot be supplied. The review wrapper and its playback
controls are documented in `compare/README.md`.

### Compare decoded DV content across known gaps

`dv/compare_dv_content.py` answers a different question from the alignment
scan: whether a complete DV and the older DV described by an exhaustive report
contain identical decoded video and audio where both have material. Whole DV
frames cannot answer this because remuxing can regenerate timecode and repack
audio while leaving the recording unchanged.

The tool chooses drop-free spans from the exhaustive report, compares every
decoded video frame in each span, discovers any exact PCM audio offset, and
then compares every overlapping audio sample in that span. It exits non-zero
if either stream differs. A one-second audio probe is used only to establish
the offset; matching that probe alone does not certify the span.

```bash
python3 dv/compare_dv_content.py exhaustive_tape.json \
    --reference complete_tape.dv --reference-start 200
```

The default is three 1,500-frame spans (about 50 seconds each). Adjust coverage
with `--spans` and `--span-frames`, and use `--json` for machine-readable
results. This is sampled content comparison; it does not turn an exhaustive
picture-alignment report into an exhaustive audio certification.

### Files that are not one-to-one derivatives

Pairing is by identical filename stem, and deliberately so: a suffix is never
stripped to force a match, because a recapture shares no frames with the
capture it replaces and comparing them produces nonsense. Anything else is
provenance, and provenance is declared rather than guessed, in a JSON manifest:

```json
{
  "tape3_recapture.dv": {
    "excluded": "recapture; no comparable ancestor"
  },
  "tape1.dv": {
    "capture": "originals/tape1_and_tape2.avi",
    "capture_start": 0,
    "capture_frames": 105678
  },
  "tape2_repaired.dv": {
    "capture": "originals/tape1_and_tape2.avi",
    "capture_start": 105678,
    "capture_frames": 115998,
    "expected_substitutions": [
      { "dv_frame": 4210, "note": "dropout repaired from a recapture" }
    ]
  }
}
```

Relative `capture` paths resolve against the manifest's own directory, so the
manifest belongs beside the media it describes. Four categories arise:

| Category | Treatment |
|---|---|
| Direct derivative | Ordinary stem pairing |
| Recapture | `excluded` — verdict `not-applicable`, never a finding |
| Segment of a combined capture | `capture`, `capture_start` **and** `capture_frames` |
| Repaired in place | The same three, plus `expected_substitutions` |

`not-applicable` is a declared fact rather than a measurement that failed, so it
is reported separately and does not make the run exit non-zero.

A declared repair that is found reports `timeline stable; N declared repair(s)
verified in place` — the substitution is expected and does not imply the
timeline moved. A declared repair that is *not* found is a finding: the
provenance record and the media disagree.

`capture_frames` is required, not optional, whenever material after the segment
belongs to another derivative. It is what makes "the segment alone" true:
without it everything following the segment is counted as tail trim and enters
the recurrence population, which can downgrade the certification because of
pictures that repeat entirely outside the range being audited. `capture_start`
frames are likewise read past without seeking and excluded. Both bounds apply
to every mode — the sampled searches are clamped to the declared range, so a
checkpoint can never resolve against material outside it.

The frame counts in the example above are illustrative. A segment's real start
and length have to be measured, not guessed: a wide-`--span` two-point run
locates the offset, and the numbers go into the manifest once known.

Auditing a segment still reads the whole combined capture, because confirming
the declared length was fully streamed requires reaching its end; frames past
the segment are read but not measured.

`inconclusive` is a real verdict, not a failure to run: a checkpoint on a
damaged frame, a static picture, or any region that is not distinctive may
match nowhere or in several places. Those are retried at nearby frames, and
anything still unresolved is reported as such rather than counted as stable.

## Never write DV with FFmpeg's DV muxer

Given audio as well as a picture, `ffmpeg ... -c copy out.dv` drops a picture
whenever the audio runs short, and still exits 0. A camcorder's audio always
runs a little short, so this lost about a frame every twelve minutes from the
first deck's captures. Even with no audio the muxer rewrites the VAUX and
subcode blocks. Cut DV by byte copy, as `dv_trim.sh` and `dv_split.sh` do, and
take it out of an AVI with `-f data`, as `avi_to_dv.sh` does.

A corrected copy that re-encodes the picture belongs in Matroska, which keeps
each audio packet's timing. `tests/python/test_no_dv_muxer_output.py` fails on
any tool that does otherwise, unless its output path is hidden in a variable.

## Notes

To check a viewing copy's timing, start with short decoded windows:

```bash
python3 dv/measure_av_sync.py --start 300 --start 3600 --picture source.dv copy.mp4
```

Offsets are added errors against the DV: positive means sound later, negative
earlier. Without `--picture`, sound placement is measured but corresponding
picture content is not verified. Still pictures and weak/periodic sound give
inconclusive results. `--output FILE` writes a new JSON report. The original
session-specific `measure_av_sync.py` is superseded by this repository tool.

For an ordered-sample check, `--sample-count-control NEW_NONAI.mp4` uses a
second AAC/MP4 made from the same DV. The control must align with DV sample
zero at the head and match the DV at each checkpoint. Its MP4 sample ordinals
then expose a constant 1024-sample priming displacement independently of
positive starts, edits, and packet timestamp spacing. Its timestamps never
replace the DV reference. Differences other than zero or 1024 need review;
neither result establishes that no change occurred between the windows.

The complete timestamp calculation reads every DV AAUX count and the copy's
MP4 sample tables, without decoding media:

```bash
python3 lib/dv_audio_drift.py --compare copy.mp4 --output-dir timing source.dv
```

This currently supports a constant-rate DV and AAC-LC/MP4 with two output
pictures per DV frame. It writes every output picture's source sample, audio
packet, picture PTS, added error, a summary with sample/timestamp precision,
and a reusable source index. Sample order and picture correspondence are
explicit assumptions until checked with decoded content. A known leading
picture offset and extra decoded samples can be supplied explicitly with
`--leading-video-frames` and `--content-delay-samples`; their defaults are
zero. Use `--index timing/source_index.npz` for another comparison of the same
DV.

Changed size, mtime, or path refuses the cached index. Unsupported edit lists,
changing DV sample rates/systems, and unexplained picture counts are refused.

Both tools require Python/numpy and FFmpeg/ffprobe. Neither measures a real
player's output or establishes absolute sync of the original recorded event.

For copies with known missing or leading pictures, the library's
`mapped_timing()` accepts an explicit output-picture to DV-field map. Unknown
correspondence is `-1`; missing source pictures and missing audio coverage are
reported rather than interpolated. The midpoint sample's phase against its
DV field is subtracted, so integer sample rounding is not counted as added
error. A timestamp calculation remains conditional on the supplied picture
map and retained sample order, even after decoded checkpoint checks.

To prepare a player test from an ordinary field-rate copy:

```bash
python3 dv/make_av_sync_probe.py --index timing/source_index.npz \
  --output-dir player-test copy.mp4
```

The new directory contains `original-timestamps.mp4`,
`constant-clock-control.mp4`, predicted event timings, and playback instructions.
The test copies the full timestamp schedule onto synthetic flashes and chirps;
the two generated MP4s carry identical encoded media data. It checks every
timestamp and decodes sample events before reporting success. The signals use
320×240 video and mono AAC, so they test timing rather than the original
picture's decoding workload. For a historical AI copy, supply the established
`--picture-map` and `--content-delay-samples` as well.

Record the actual screen and speaker output together. Keep the setup fixed
between the native-timestamp and control files and allow for the recording
device's own A/V offset and sound travel time. Continuous playback tests
accumulated timing; seeking tests seeking. No player statistic alone proves
the output follows timestamps.

Times given to `dv_trim.sh` come straight from `extract_boundary_frames.sh`'s
table -- the same pts value works for either `--start` or `--end`, and
`dv_trim.sh`'s header explains why. Reading the cut point off mpv's OSD instead
is the usual cause of a trim landing a frame or two out.

`extract_boundary_frames.sh` writes to `/tmp/boundary_frames`, which it replaces
on every run. Nothing there is a record; copy out anything worth keeping.

The 1 GB split artifacts that old `dvgrab` runs produced are not a concern for
new captures: `capture/digital8/capture_tape.sh` and `capture_passthrough.sh`
pass `--size 0` to disable size-based splitting and let `--autosplit` divide
recordings by scene instead.
