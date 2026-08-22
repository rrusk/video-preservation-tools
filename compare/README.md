# Video Comparison Tools

The normal comparison workflow is provided by these two main scripts:

- [`dual_compare.sh`](dual_compare.sh) compares two captures, transfers,
  or processed versions of the same video.
- [`../dv/dv_annotate.sh`](../dv/dv_annotate.sh) plays a DV capture -- alone, or
  beside a second video of the same tape -- while recording chapters and
  glitches on the DV timeline.

The scripts in this directory support those workflows or provide narrower
diagnostic and rendering functions.

An **encode** is a copy made by compressing picture or sound; a **remux**
copies already-encoded tracks into a container without encoding them again.
For example, adding chapters can change an MP4's size and modification date
while leaving its encoded picture and sound unchanged. See
[video terms](../docs/video-terms.md) for codecs, containers, CRF quality
settings, frame rates and the measurement abbreviations used below.

## Compare two versions side by side

For a video and an enhanced copy of it, which start at the same moment:

```bash
compare/dual_compare.sh --aligned original.mp4 enhanced.mp4
```

The two play side by side in mpv windows, kept in step. With `--diff` they
share one window instead, and `Tab` switches it between side by side and a
picture of their differences. Two separate captures or transfers of the same tape start at
different moments, so leave out `--aligned`: the script finds the offset from
the sound, lets you confirm it frame by frame in a browser page, then plays
both.

```bash
compare/dual_compare.sh capture.dv dvd_transfer.mpg
```

The keys are listed in [docs/mpv-keybindings.md](../docs/mpv-keybindings.md).
Every other comparison tool, by what you are comparing, is listed under
[Which tool to use](#which-tool-to-use).

### What the alignment terms mean

A **blink comparison** alternates frames from the two videos so you can see
whether they show the same moment. A **nudge** moves one input by a frame
to improve the match. Saving the offset records that timing relationship.

A **calibration point** records the offset at one position. Several points
form the **drift model**, which estimates the offset between those positions
as two captures gradually drift or lose frames. Alignment here means matching
times, not moving or resizing one picture over another.

A **comparison session** is the saved alignment and playback position for
one pair of files. Its folder name uses the two filenames; it does not
require a particular collection naming scheme.

## Which tool to use

Find what you are comparing; each table lists the tools for it.

### Watch two versions together

| To | Use |
|---|---|
| See two copies side by side, kept in step: the usual start | `dual_compare.sh` ([above](#general-comparison-dual_comparesh)) |
| Check frame by frame whether two copies show the same moment | `blink_compare.sh`, which `dual_compare.sh` opens for you |
| Mark glitches and chapters on a DV beside a second copy of the tape | [`dv_annotate.sh`](../dv/dv_annotate.sh) ([above](#dv-review-and-annotation-dv_annotatesh)) |
| Find the same moment in two copies by eye, when their sound cannot | `dual_vlc.sh` ([below](#manual-event-timing-with-vlc)) |

### Two captures of the same tape

| To | Use |
|---|---|
| Compare damage flagged in two separate playbacks of a tape by eye | [`compare_capture_units.py`](../capture/QualityChecks/Dropouts/compare_capture_units.py) |
| Compare two captures of the same digital DV/Digital8 recording frame by frame | `compare_dv_captures.py` ([below](#two-captures-of-the-same-dv-recording)) |
| Compare their DV structure, metadata and frame hashes | `compare_dv_data.sh` |
| List the DV frames whose bytes differ, and which parts of each frame | `compare_dv_frame_bytes.sh` |
| Review the clips around each missing frame | `review_dropped_frame_clips.sh` ([above](#dropped-frame-clip-review)) |

### A file and its re-encode or remux

| To | Use |
|---|---|
| Compare the first video and first audio stream's encoded payloads after a remux or chapter edit | `compare_encoded_streams.sh` |
| Find every decoded frame that differs or is missing | `compare_frames.sh` |
| Compare a re-encode with the previous one, and see whether the differences stay near a repair | `compare_reencode.sh` |

### Saved alignments

| To | Use |
|---|---|
| Check the alignment at many points along a whole video | `blink_survey.sh` ([below](#specialized-blink-survey)) |
| Audit saved comparison sessions: structure, provenance and coverage | `audit_alignment_sessions.py` ([below](#auditing-retained-alignment-records)) |
| Measure saved alignment points again from the pictures | `audit_alignment_points.py` |

### Share a comparison

| To | Use |
|---|---|
| Render a labelled side-by-side or animated-wipe video clip | `render_video_comparison.sh` ([below](#rendering-a-comparison-clip)) |

Inputs can come from any processing tool. To compare part of an enhanced or
upscaled video, give the matching clips to `dual_compare.sh` or
`blink_compare.sh`; no external pipeline's folder layout is required.

## Primary comparison workflows

### General comparison: `dual_compare.sh`

```bash
compare/dual_compare.sh [OPTIONS] LEFT_VIDEO RIGHT_VIDEO
```

For independent captures, `dual_compare.sh`:

1. Estimates where the same audio event occurs in each video.
2. Opens `blink_compare.sh` for frame-level alignment.
3. Plays synchronized videos in adjacent mpv windows.

The left argument is shown in the left window and the right argument in the
right window. A session directory is named for that pair, so if the same two
files are given in the opposite order and only the earlier session exists, the
script offers to exchange left and right and reuse it as it is.

The nudge keys step the right window, and a container with no frame index (a
DVD's MPEG program stream, for instance) cannot step backwards, so when the
right file lacks an index and the left has one the script warns and offers to
exchange them; a session saved for the old order is mirrored into the new one.
An un-indexed input on either side is played with a short demuxer preroll so
its seeks land on the exact frame. The reported offset is explicitly:

```text
LEFT event time - RIGHT event time
```

For example, if an event occurs at 10 seconds in the left video and 15 seconds
in the right video, the offset is `-5` seconds.

Use `--aligned` when comparing an original with a processed or upscaled version
whose timeline has not changed:

```bash
compare/dual_compare.sh --aligned original.mkv upscaled.mkv
```

An `--aligned` comparison of a pair with no saved session writes nothing under
the comparison root. When it ends, it says where playback stopped and asks
whether to save that. Stopping at the launch position without saving any S
points needs no question and leaves no session, including when that position
is zero. The save question accepts only y or n entered after it appears; keys
typed during playback are discarded.

Yes makes the pair's session folder with the alignment and that position, and
the next `--aligned` run of the pair offers to resume there. An interruption
(Ctrl+C, terminal closure, or termination), closed input at the save prompt,
or a failed save retains useful work for recovery; an unchanged session is
removed. The terminal prints a guarded `cp -r -T` command into the pair's
permanent `compare_<left>_vs_<right>` folder under the comparison root,
followed by a command preserving the playback options and labels.

Copy it there before system temporary files are cleared. The next ordinary
`--aligned` run finds the recovered session and offers to resume. An existing
destination is left unchanged: inspect it before choosing where to keep the
recovery. Saves are assembled in a separate folder and published only when
complete, so a failed copy cannot leave a partial pair folder. An explicit
`--compare-dir` must exist and be writable before playback begins; a dangling
storage symlink is rejected even for a temporary session.

`--debug` writes its logs to a session folder. Tools that walk through many
pairs pass `--no-save`, which saves nothing, asks nothing and leaves any saved
session for the pair unused. It reuses an existing ISO extraction and keeps
the given input order without asking about an index swap.

Measured derivative timelines are cached outside comparison sessions in
`${XDG_CACHE_HOME:-~/.cache}/video-preservation-tools/derivative-timelines/`.
Discarding a session keeps this measurement cache. Changes to either the copy
or its source invalidate the measurement; calibration points and playback
positions are never stored in that cache. If the cache is unavailable, the
measurement still runs normally.

For example, compare two encodes of the same short source clip, made at the
same resolution with different CRF quality settings:

```bash
compare/dual_compare.sh --diff --aligned \
    clip-crf16.mp4 \
    clip-crf23.mp4
```

If the clips lack display-aspect metadata, supply the intended
aspect ratio explicitly:

```bash
compare/dual_compare.sh --diff --aligned --video-aspect 4:3 \
    clip-crf16.mp4 \
    clip-crf23.mp4
```

Difference mode also accepts inputs with different stored resolutions, such
as a DV source and its upscale. The left input is scaled to the right input's
dimensions for the pixel comparison:

```bash
compare/dual_compare.sh --diff --aligned source.dv upscaled.mp4
```

The default `grainextract` display uses grey for identical pixels. To use
black for identical pixels instead:

```bash
compare/dual_compare.sh --diff --aligned --blend-mode difference \
    original.mkv processed.mkv
```

For videos that require alignment, first run the normal workflow so that it
creates a comparison session:

```bash
compare/dual_compare.sh old_transfer.mkv new_transfer.mp4
```

The saved alignment can then be reused in difference mode:

```bash
compare/dual_compare.sh --diff \
    --resume ~/VideoPreservation/comparisons/compare_old_transfer_vs_new_transfer \
    old_transfer.mkv new_transfer.mp4
```

Important playback controls include:

| Key | Action |
|---|---|
| `Space` | Pause or resume both videos |
| `Left` / `Right` | Seek both videos by 5 seconds |
| `Down` / `Up` | Seek both videos by 1 minute |
| `Shift+Page Down` / `Shift+Page Up` | Seek both videos by 10 minutes |
| `,` / `.` | Step both videos by one frame |
| `z` / `x` | Move the right video back or forward one frame |
| `Z` / `X` | Move the right video back or forward two seconds |
| `S` | Save the live (nudged) offset into `alignment.json` at this position; pause first |
| `=` | Re-sync the right video to the drift model here, discarding unsaved nudges |
| `t` | Toggle half speed / normal on both videos |
| `h` | Show the concise control reference |
| `q` | Quit both windows |

Captures drift against each other by a few frames per hour. Each blink
Save Offset and each `S` press adds an `{secs, offset}` calibration point to
`alignment.json`'s `offset_points`; playback start, seeks and the resume-time
realign all follow a piecewise-linear model over those points, so nudging
once at a position corrects every later session there.

A blink's offset is the offset of the pair it shows. The requested time and
offset fall between frames on two different frame grids, so `blink_compare.sh`
takes the frame nearest each requested time by the files' own timestamps, cuts
both strips by those timestamps (a DVD's start at about half a second
included), and reads the centre pair's times back from the frames it
extracted; Save Offset subtracts the nudge from that pair's offset and records
the left frame's own time.

The terminal and the page show the centre pair beside the offset asked for.
Inputs of different frame rates are resampled to one rate, and there the
pair's offset is predicted rather than read.

Run `compare/dual_compare.sh --help` for options including resumed sessions,
automatic deinterlacing, display selection, and real-time difference mode.

### Dropped-frame clip review

`dv/render_dropped_frames.py --clips` creates aligned `*_WORKING.mp4` and
`*_COMPLETE.mp4` pairs around every reported missing frame. `WORKING` is the
DV being checked; `COMPLETE` is the verified reference that still contains
the missing frames. These labels describe this comparison, not required
filenames for your own captures. Review every pair
in one video's output directory in capture order with:

```bash
compare/review_dropped_frame_clips.sh \
    dropped_frames/tape
```

The wrapper launches the ordinary `dual_compare.sh --aligned --no-save`
two-window view, so nothing is saved and nothing is asked between pairs.
`WORKING` is on the left and in the left ear; `COMPLETE` is on the right and in
the right ear. Press `q` to close the current pair and advance to the next.
Press `Space` to pause and `,` / `.` to step by one frame; use the synchronized
seek controls to replay part of a clip manually. Use `Ctrl-C` to stop the
sequence.

Pixel-difference viewing is optional:

```bash
compare/review_dropped_frame_clips.sh --diff CLIP_DIR
```

In that mode, `Tab` toggles the combined side-by-side and difference views.

The renderer reads the JSON report that
`dv/check_capture_alignment.py --exhaustive --json` prints. Making that
report, and the reference the renderer needs, is described under
[Render the dropped-frame evidence](../dv/README.md#render-the-dropped-frame-evidence).
This section covers viewing the generated clip pairs.

Resume at a particular event, select software rendering, or inspect the plan
without launching mpv:

```bash
compare/review_dropped_frame_clips.sh --from 87643 CLIP_DIR
compare/review_dropped_frame_clips.sh --software-render CLIP_DIR
compare/review_dropped_frame_clips.sh --dry-run CLIP_DIR
```

### DV review and annotation: `dv_annotate.sh`

```bash
dv/dv_annotate.sh CAPTURE.dv
dv/dv_annotate.sh CAPTURE.dv OLDER_TRANSFER.mpg
```

Use this for the end-to-end review of a DV capture. Given the DV alone, it
plays in one window. Given a second video of the same tape as well -- an older
DVD or other transfer, another capture, or an enhanced copy -- it uses the same
audio alignment, blink alignment, and synchronized mpv playback approach as
`dual_compare.sh`. Either way it adds:

- `g` to record a glitch at the current DV time.
- `c` to record a chapter at the current DV time.
- `e` to edit the title of the chapter containing the current DV time.
- `Delete` to delete that chapter after confirmation.
- `Page Up` and `Page Down` to jump to the previous or next chapter.
- `h` to toggle the complete help in place of the bottom status line.
- `S`, side by side, to save a corrected comparison offset after compensating
  for drift.

Side by side, the `.dv` input is always placed in the right window, regardless
of argument order. Chapters and glitches are recorded on its own timeline under:

```text
<DV_DIR>/<DV_STEM>.annotations/
```

See the script's `--help` output and
[`../chapters/README.md`](../chapters/README.md) for the complete annotation
workflow.

## Manual event timing with VLC

When automatic audio matching is unsuitable, run:

```bash
compare/dual_vlc.sh LEFT_VIDEO RIGHT_VIDEO
```

The script launches two labelled VLC windows, then waits for timestamp input in
the terminal from which it was started. Find one unmistakable event in both
videos and enter the time displayed in each VLC view. Useful VLC controls are:

- `E`: step one frame forward.
- `Shift+Left` / `Shift+Right`: jump three seconds.
- Click VLC's time display to enter a timestamp.

The script reports both event times and their difference. Close the VLC windows
or press `Ctrl+C` in the terminal to quit.

## Two captures of the same DV recording

A tape recorded digitally (DV, Digital8) and captured twice should give the
same data frame for frame. `compare_dv_captures.py` says where it does not,
and what each difference is:

```bash
compare/compare_dv_captures.py --first-name new --second-name old \
    new/dv_2004.05.29_09-42-06.avi old/dv.20040529-094206.avi
compare/compare_dv_captures.py --report diffs.json --stills stills --pairs pairs.tsv
```

Frames are taken from each input byte for byte (the data muxer, never the DV
muxer, which rewrites subcode and VAUX on every frame) and paired by picture
data, so a frame one capture dropped or repeated is named instead of making
every later frame differ. Each paired frame is one of:

- **identical**;
- **metadata only**: block ID bits, the header block, subcode timecode and
  date packs, VAUX, AAUX packs other than the source pack, or unused audio
  slots: data outside the picture and sound. The log says what differs: each
  header byte with its values (a bit that alternates frame by frame in both
  copies, one frame out of step, is named as that), the packs one copy holds
  where the other's is empty or different, and the block ID bits.

  Subcode packs and block ID bits are read from the tape on every playback, so
  two playbacks on the same machine can differ in a few of them;
- **picture**: video block data differs. A deck marks a block it could not
  read with a nonzero status (STA) nibble, so the marks say which copy is
  damaged; a marked block whose data equals the previous frame's is that deck
  repeating it. The frame is decoded, one frame per FFmpeg run, to measure
  how many pixels change, by how much, where, and in which field rows;
- **sound**: the samples a frame plays differ, or its AAUX source pack does.
  The pack sets how many samples the frame plays and at what rate and
  quantization, so a pack that differs changes the sound even where every
  sample byte is the same. A sample a deck could not read is coded 0x8000,
  and FFmpeg plays it as silence. A copy is blamed only for unreadable samples
  where the copies differ; ones both copies share are reported but blame
  neither.

A difference neither copy marks is reported as unexplained, for checking by
eye. `--stills` writes one PNG for each picture difference, sized for a
3840x2160 screen at 100%. It shows:
- a heading with what differs;
- both whole frames beside a map of where they differ (red where the change is
  visible, more than 16 levels; yellow where it is slight);
- the changed area of each copy enlarged as far as it fits (2-8x, whole pixels,
  so the two fields stay apart), with marks at the edges at the rows and
  columns that differ.

Sample-level audio is described for 16-bit 525/60 audio; other audio is
compared by block, and the summary says so.

FFmpeg's "Concealing bitstream errors" message comes from those status marks.
A decode of both files cannot say which file it came from, which is why the
marks are read from the blocks themselves.

## Rendering a comparison clip

After determining corresponding event times, create a shareable clip with:

```bash
compare/render_video_comparison.sh \
    -t LEFT_TIME -o LEFT_MINUS_RIGHT \
    -l "Original" -L "Processed" \
    LEFT_VIDEO RIGHT_VIDEO output.mp4
```

Use `-d` to set the duration and `-w` for an animated wipe instead of the
default side-by-side layout. Existing output is preserved unless `--force` is
supplied; replacement occurs only after a complete new clip has rendered.
Run the script with `--help` for all options.

The renderer preserves the left input's sample aspect ratio. If that metadata
is missing, use `--display-aspect W:H` (for example `--display-aspect 4:3`) to
derive the correct output SAR instead of stretching the encoded raster.

## Specialized blink survey

`blink_survey.sh` remains available for generating browser-based samples at
regular intervals across a long recording. It is not part of the normal
`dual_compare.sh` or `dv_annotate.sh` workflow. Use it only when a persistent
survey index is more useful than synchronized playback:

```bash
compare/blink_survey.sh \
    -o LEFT_MINUS_RIGHT -i 5 LEFT_VIDEO RIGHT_VIDEO
```

## Auditing retained alignment records

`dual_compare.sh` keeps each saved comparison in
`comparisons/compare_<LEFT_STEM>_vs_<RIGHT_STEM>/` under the preservation
folder, and `dv_annotate.sh` keeps its sessions as runs in `non-ai/`; with
`--compare-dir DIR` both use `DIR/compare_<LEFT_STEM>_vs_<RIGHT_STEM>/`
instead. [Where the tools put their output](../docs/output-layout.md) has the
details. The durable record is `alignment.json`, including the
`offset_points` accumulated by blink saves and `S` presses. Generated `align_*`
blink frames are working files and are removed after their result has been
adopted.

Keep each complete `compare_*` session with the archival media collection it
describes when that collection is copied, moved, or backed up. An alignment
describes a pair of captures, so keep one session directory with the
collection containing the corresponding DV and MPG rather than making
unrelated copies beside each individual file. This preserves the obvious
association between the record and its media; relying only on a large general
comparisons directory can make the correct record difficult to identify years
later.

Setting `VIDEO_PRESERVATION_ROOT` to the archival collection's
preservation-metadata root, or using `--compare-dir` to select a comparisons
directory within that collection, provides this layout.

Alignment sessions are project records and are not required by a standalone
MP4. Saved records contain absolute input paths and size fingerprints; after
media is moved, the record remains useful evidence and its `compare_*` name
still identifies the pair, but an audit will report the old paths as missing
until the original layout is restored or a new alignment is made.

An alignment is not a chapter list. Once MPG marks have been visually reviewed,
the sibling `.annotations/chapters_raw.tsv` is the editable source of truth and
`chapters.txt` is its generated application form. Once those chapters are
embedded in a finished MP4, that MP4 is self-contained for playback and
extraction. The alignment remains optional provenance; deleting it does not
remove or invalidate reviewed annotations or embedded chapters, but does give
up convenient reconstruction and audit evidence.

Run the session auditor after completing a batch, before translating chapters,
after moving or replacing media, or after changing alignment logic:

```bash
compare/audit_alignment_sessions.py \
    "${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/comparisons" \
    --json /tmp/alignment-session-audit.json
```

It checks that media still exists and matches saved size fingerprints, reports
legacy/mixed provenance, maximum calibration gaps, conflicting nearby offsets,
outstanding recovery spot-checks, and whether a derived chapter seed contains
the authoritative session's current points. It does not decode video or modify
anything. Pass the directory selected with `dual_compare.sh --compare-dir`
instead if you used a custom location. The auditor expects
`compare_*/alignment.json` directly below that directory and fails if no
sessions are found. It does not scan `dv_annotate.sh`'s default
`non-ai/<run-id>/artifacts/` layout; use `--compare-dir` when creating
`dv_annotate.sh` sessions you want to include in this directory audit.

To prove that a planned batch is complete, supply requirements as JSON:

```json
{
  "sessions": [
    {
      "name": "compare_old_transfer_vs_new_capture",
      "span": [0, 7200],
      "checkpoints": [30, 1800, 3600, 5400, 7170]
    }
  ]
}
```

```bash
compare/audit_alignment_sessions.py COMPARISON_DIR \
    --requirements required-alignments.json --strict
```

Checkpoint seconds are on the RIGHT timeline, consistent with the saved
relationship `RIGHT = LEFT - offset`. The default matching tolerance is ten
seconds. `--strict` also treats warnings such as excessive gaps or stale chapter
seeds as failure.

Use the visual point auditor when playback no longer resembles the original
blink comparison, after changing seek/extraction behavior, or when deciding
whether old alignment points need manual review:

```bash
compare/audit_alignment_points.py \
    "${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/comparisons" \
    --revision fixed-target-preroll-v2 \
    --output /tmp/alignment-point-audit.json
```

It decodes a fixed target-relative window around every selected point, compares
several anchors against nearby RIGHT frames, and reports a suggested frame
nudge, median score, runner-up ratio, and anchor agreement. It is deliberately
read-only: a nonzero suggestion is evidence to open a blink comparison, not
permission to rewrite `alignment.json`. Static, repetitive, damaged, or
substantially different captures can produce low-confidence results.

Anchor agreement is a small-sample heuristic, not a high-precision percentage.
With the default 61-frame window it uses four anchors, so the reported value
moves in increments of 0.25 and the confidence gate requires at least three of
the four anchors to agree. `--max-nudge` must be at least 2 so a meaningful
non-adjacent runner-up exists for the confidence ratio.

`audit_alignment_points.py` requires FFmpeg, NumPy, and OpenCV (`cv2`). If
NumPy or OpenCV is unavailable, it stops, shows installation instructions, and
asks whether to quit or continue without the visual portion. Continuing writes
a report explicitly marked `visual_audit_skipped`; it never silently
substitutes a non-visual result. On Debian or Ubuntu:

```bash
sudo apt install python3-numpy python3-opencv
```

There is no prompt when standard input is not interactive. Such automation
fails unless the caller explicitly passes `--continue-without-visual`.

The separately invoked session auditor uses only Python's standard library.

## Dependencies

The complete set varies by tool. Common dependencies are `bash`, `ffmpeg`,
`ffprobe`, `python3`, `mpv`, VLC, `xdg-open`, and `socat`.
`compare_dv_data.sh` also uses `mediainfo`. On Ubuntu, install the needed
packages with `apt`.

Independent analogue captures may slowly drift because of tape-speed and
capture-clock differences. Recheck alignment later in a long recording rather
than assuming one offset remains frame-accurate throughout.
