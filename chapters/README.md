# Chapters

Chapter marks let a player jump straight to each part of a video.
`chapters.sh` marks chapters while you watch, edits them, and writes them
into MP4 and MKV files.

## Start here

| What you have | Where to start |
|---|---|
| A finished MP4 or MKV | [Add chapters to a video](#add-chapters-to-a-video) |
| A DV capture of a tape | [Chapters for a DV capture](#chapters-for-a-dv-capture) |
| A DVD transfer (an MPEG-2 `.mpg`) and no DV capture of the tape | [A DVD transfer on its own](#a-dvd-transfer-on-its-own) |
| A DV capture with chapters and a DVD transfer of the same tape | [A DVD transfer of a tape you also captured](#a-dvd-transfer-of-a-tape-you-also-captured) |

Every tool, by what you have, is listed under
[Which tool should I use?](#which-tool-should-i-use).

## Add chapters to a video

Complete the [installation steps](../README.md#getting-started) and run the
commands from the repository root. The video can be anywhere; replace
`video.mp4` below with its quoted path. Work on a copy if you want to retain
the original video's metadata unchanged.

Open the video and mark chapters as you watch:

```bash
chapters/chapters.sh viewer-edit --new video.mp4
```

The video opens in mpv, paused at the start. Press `a` to add a chapter where
you are, `r` to rename the current chapter, `d` to delete it and `m` to move
it to where you are; `PgUp`/`PgDn` jump between chapters, Space plays, `h`
lists the keys and `q` quits. Chapters the video already has are imported
first.

The marks are kept beside the video, in `video.annotations/`, and when you
quit you are asked whether to write them into the video: an MKV is changed in
place, an MP4 is rewritten without re-encoding. Next time, leave out `--new`;
it never overwrites marks you already have.

### From a typed list

For an MKV or MP4 outside the `.annotations` workflow, create a text file containing
one title and timestamp per line:

```text
Introduction 0:00
Opening Scene 2:15
Credits 1:04:30
```

Then run:

```bash
chapters/chapters.sh apply video.mkv chapters.txt
chapters/chapters.sh apply video.mp4 chapters.txt
```

The unified command converts the standalone list automatically and
shows the resolved inputs before asking permission to modify the video. MKV
metadata is changed in place; MP4 is remuxed, meaning its container is rewritten
while the encoded picture and sound are copied without another encode.
Use `--dry-run` to inspect the plan or `--yes` for an intentional unattended
run.

## Chapters for a DV capture

If you intend to trim, [trim the capture first](../dv/dv_trim.sh).
Chapter marks use the capture's timeline: trimming the head afterward makes
them late by the removed duration. The marks live in `capture.annotations/`.

Mark them while you watch the capture with
[`dv/dv_annotate.sh`](../dv/dv_annotate.sh): `c` adds a chapter, `e` renames
the current one, `Delete` removes it and `PgUp`/`PgDn` jump between them.
`g` marks a glitch in the same pass.

```bash
dv/dv_annotate.sh capture.dv
```

[`video_processing/batch_enhance_video.sh`](../video_processing/batch_enhance_video.sh)
embeds them in the copy it makes to watch or share. To write marks edited
later into a copy you already made:

```bash
chapters/chapters.sh apply copy.mp4 capture.annotations/chapters.txt
```

### Stage an existing chapter list for encoding

If a DV already has a standalone `chapters.txt` containing `Title MM:SS`
lines, you can use it without creating annotations in the archive directory.
This is useful when the archive is mounted read-only and you want chapter
keyframes in a new viewing copy. The batch encoder reads only
`<stem>.annotations/chapters.txt` beside its input, in OGM format; it does not
automatically read a standalone list beside the original DV.

Stage a symbolic link to the DV beside a converted chapter list in a temporary
folder. No video data is copied, and the archive is unchanged. The batch then
forces keyframes at the chapter marks during encoding and embeds the chapters
in the output. Keyframes help later chapter-range extraction start near the
chosen marks without re-encoding. Applying chapters to a finished video with
`chapters.sh apply copy.mp4 chapters.txt` is simpler if you only need chapter
navigation, but cannot add those keyframes.

Run from the repository root, replacing the two absolute input paths:

```bash
source_dv="/path/to/archive/tape.dv"
source_chapters="/path/to/archive/chapters.txt"
stem=$(basename -- "${source_dv%.*}")
staging_root="${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/tmp"
mkdir -p -- "$staging_root"
stage_dir=$(mktemp -d "$staging_root/dv-chapters.XXXXXX")
staged_dv="$stage_dir/$(basename -- "$source_dv")"
printf 'Keep this staging path until the job is finished: %s\n' "$stage_dir"

mkdir -- "$stage_dir/$stem.annotations" &&
ln -s -- "$source_dv" "$staged_dv" &&
python3 chapters/libexec/convert.py "$source_chapters" \
    -o "$stage_dir/$stem.annotations/chapters.txt" &&
video_processing/batch_enhance_video.sh \
    --source-type vhs --scale 1 --frame-rate 60 --crf 23 --audio aac \
    --settings-in-name "$staged_dv"
```

Choose `hi8` or `digital8` instead of `vhs` for those original recordings, and
choose the other settings using the
[batch enhancement guide](../video_processing/README.md#batch-enhancing-tape-captures).
This example converts a plain-text list; if yours is already OGM
(`CHAPTER01=...`, `CHAPTER01NAME=...`), copy it to the staged `chapters.txt`
instead of running the converter.

**The batch does not remove this manually created staging folder**, even
after success. It leaves the DV link and converted chapter list under
`~/VideoPreservation/tmp/` (or the configured preservation root). Keep them
while an interrupted or failed job still needs to resume. To resume, rerun
only the batch command with the existing staging path and the same settings;
do not create another staging folder. After the batch reports success and you
have checked the output video and its embedded chapters, remove the staged
files so `tmp` does not accumulate old jobs. In the same shell, with the
variables above:

```bash
rm -- "$staged_dv" "$stage_dir/$stem.annotations/chapters.txt"
rmdir -- "$stage_dir/$stem.annotations"
rmdir -- "$stage_dir"
```

These commands remove the link, not the original DV. They retain the original
chapter list and the processing run under `non-ai/`, including its output,
logs and chapter artifact. If you edited the staged chapters, save those edits
to a permanent location before cleanup. To reproduce the run after cleanup,
recreate the staging inputs; its recorded temporary input path will no longer
exist.

## Where the marks are kept

Chapter marks belong to the video they were made on, and are kept beside it.

These companion files are called **sidecars** or **annotations**. In the
paths below, `<stem>` is the filename without its extension: for `tape.dv`,
the annotation directory is `tape.annotations/`.

```text
<media_dir>/<stem>.annotations/chapters_raw.tsv  # editable source of truth
<media_dir>/<stem>.annotations/chapters.txt      # derived OGM chapter file
```

Do not hand-edit `chapters.txt` when `chapters_raw.tsv` exists. The editing
tools regenerate it from the raw file. `libexec/` holds `chapters.sh`'s
implementation; its `cut_scan.py` can be run by hand to see the scene-cut
measurements behind an alignment report.

When chapters come from another capture, **seeding** copies their titles and
gives them draft positions on the target video. **Placement** refines those
positions against the target's pictures; audit and review check the result.
A seeded set is a starting point, not a finished chapter list.

See [video terms](../docs/video-terms.md) for containers, metadata, timestamps,
and the TSV and OGM text formats used for chapter files.

## Which tool should I use?

Find what you have; each table lists what you can do with it. Tools in other
folders are linked.

### A finished MP4 or MKV

| To | Use |
|---|---|
| Mark chapters while watching it | `chapters.sh viewer-edit --new video.mp4` |
| Add chapters from a typed list, one `Title 1:23` per line | `chapters.sh apply video.mp4 list.txt` |
| Rename, move or delete the chapters it already has | [`daily_chapters.sh edit`](daily_chapters.sh), for any MP4 or MKV; an interrupted session can be resumed ([details](#edit-chapters-in-a-daily-video)) |
| Copy its chapters to another encode of the same video, or compare the two | [`daily_chapters.sh copy`, `compare`](daily_chapters.sh) |
| Check its chapters land on scene cuts | [`check_chapter_alignment.py`](check_chapter_alignment.py) `--embedded video.mp4` |
| Cut selected chapters out into a new file | [`extract_chapter_range.sh`](../video_processing/extract_chapter_range.sh) |

### A daily video from camcorder clips

A [daily video](../video_processing/README.md#what-is-a-daily-video) is made
with a chapter at each clip, named with its date and time. Renaming them to
say what each clip shows, such as "Birthday cake" or "Walk on the beach",
is the usual next step.

| To | Use |
|---|---|
| Rename the chapters to say what each clip shows | [`daily_chapters.sh edit`](daily_chapters.sh) |
| Copy the chapters to another encode of the same day | [`daily_chapters.sh copy`](daily_chapters.sh) |

#### Edit chapters in a daily video

`daily_chapters.sh edit` works on any chaptered MP4 or MKV, not only a daily
video. It reads the video's embedded chapters into a persistent sidecar, opens
the chapter viewer, and writes the reviewed changes back without encoding. It
reports stream layout and silent audio tracks too. The working files live
beside the video in `*.daily-chapters-recovery.annotations`.

After the viewer closes, the tool asks whether to apply the edits. Enter
accepts; discarding them requires `n` followed by `DISCARD`. This is the one
prompt that controls the write-back.

If the viewer fails or the session is interrupted, the chapter files and
review log remain beside the unchanged video. The next edit offers to resume,
apply, or explicitly discard them. Successful edits and abandoned sessions
with no changes remove the working sidecar.

The video's directory must be writable so edits can be saved as you work.
An MKV must also be writable because it is updated in place. An MP4 is
replaced atomically, so directory permission controls replacement. Copy a
video from a read-only archive to writable storage before editing it.

The tool requires `flock` from `util-linux` to prevent concurrent edits of the
same sidecar. `daily_chapters.sh compare` is read-only; `copy` refuses a target
whose duration differs by more than `--tolerance` (default 1 s), unless you
supply `--force`.

### A DV capture of a tape

| To | Use |
|---|---|
| Mark chapters and glitches while watching it, alone or beside another copy of the tape | [`dv_annotate.sh`](../dv/dv_annotate.sh) |
| Review or move the marks while watching | `chapters.sh viewer-edit capture.dv` |
| Edit the marks as text | `chapters.sh text-edit capture.dv` |
| Check the marks land on scene cuts | [`check_chapter_alignment.py`](check_chapter_alignment.py) `capture.dv` |
| Correct the times: shift them after a trim, undo a drift, or fix one mark | [`retime_chapters.py`](retime_chapters.py); for marks rounded to milliseconds, [`snap_chapters_to_frame.py`](snap_chapters_to_frame.py) first |
| Make copies with the chapters in them | [`batch_enhance_video.sh`](../video_processing/batch_enhance_video.sh), which embeds them while encoding |
| Add the marks to a copy made earlier | `chapters.sh apply copy.mp4 capture.annotations/chapters.txt` |
| Add them to every copy in a folder | [`hi8dv_batch_apply_chapters.sh`](hi8dv_batch_apply_chapters.sh) `--target-dir DIR`, for any DV capture |

### A DVD transfer, with no DV capture of the tape

The steps are under [A DVD transfer on its own](#a-dvd-transfer-on-its-own).

| To | Use |
|---|---|
| Use the chapters authored on the disc | [`dvd_extract.sh`](../dvd_preservation/dvd_extract.sh), then [`dvd_add_chapters.sh`](../dvd_preservation/dvd_add_chapters.sh) on the encoded copy |
| Name the disc's chapters | [`ocr_chapter_names.py`](../dvd_preservation/ocr_chapter_names.py) reads a photo or PDF of the cover's list; [`extract_dvd_menu_labels.sh`](../dvd_preservation/extract_dvd_menu_labels.sh) shows the disc's menus to copy them from; [`edit_chapter_names.py`](../dvd_preservation/edit_chapter_names.py) matches the names to the chapters |
| Mark your own chapters while watching the MPG | `chapters.sh viewer-edit --new tape_trimmed.mpg` |
| Encode every trimmed MPG (`*_trimmed.mpg`) in a folder, its chapters embedded | [`batch_denoise_dvd_mpg.sh`](../video_processing/batch_denoise_dvd_mpg.sh) |
| Cut one chapter out of the MPEG-2 itself | [`extract_mpg_chapter_range.sh`](../dvd_preservation/extract_mpg_chapter_range.sh) |

### A DV capture and a DVD transfer of the same tape

The steps are under
[A DVD transfer of a tape you also captured](#a-dvd-transfer-of-a-tape-you-also-captured).

| To | Use |
|---|---|
| Align the two | [`dual_compare.sh`](../compare/dual_compare.sh) `tape_trimmed.mpg capture.dv` |
| Start the DVD's chapters from the DV's | [`seed_mpg_chapters.sh`](seed_mpg_chapters.sh) |
| Place each mark on the DVD's own pictures | [`place_mpg_chapters.py`](place_mpg_chapters.py); writes only with `--apply` |
| Audit the marks, then review what the audit flags | [`audit_translated_chapter_cuts.py`](audit_translated_chapter_cuts.py), then [`review_translated_chapter_cuts.py`](review_translated_chapter_cuts.py) |
| Encode or cut the MPG | as for a DVD transfer with no DV capture, above |

### A folder of finished videos

| To | Use |
|---|---|
| Find the videos that have chapters | [`find_chaptered_videos.sh`](find_chaptered_videos.sh) |
| Report every chapter of every video | [`extract_chapters_from_videos.sh`](extract_chapters_from_videos.sh) |
| Write a compact index for people watching them | [`generate_video_chapter_index.py`](generate_video_chapter_index.py) |

## From a DV capture to a chaptered copy

When run from the video-preservation-tools repository root:

```text
dv/dv_trim.sh
        ↓
dv/dv_annotate.sh             create chapters while watching the DV
        ↓
chapters/chapters.sh viewer-edit   review and visually refine
        ↓
chapters/chapters.sh text-edit     optional typed corrections
        ↓
video_processing/batch_enhance_video.sh   encode, force chapter keyframes and embed
```

Choose the source type and encoding settings in the
[batch enhancement guide](../video_processing/README.md#batch-enhancing-tape-captures).
If you already have an enhanced MKV or MP4, `chapters/chapters.sh apply` can
write the marks into it without encoding again; it does not add keyframes.

`dv_annotate.sh` always records chapter times on the DV's own timeline. Side by
side with a second video, its alignment offset is only for synchronized
comparison and is never applied to chapter timestamps.

`dv_annotate.sh` saves a new session in
`$VIDEO_PRESERVATION_ROOT/non-ai/<run-id>/artifacts/` (the root defaults to
`~/VideoPreservation`). With `--compare-dir DIR`, a two-video session instead
uses `DIR/compare_<LEFT_STEM>_vs_<RIGHT_STEM>/`. In either layout,
`alignment.json` is retained comparison provenance; generated blink frames
are disposable working files. `dual_compare.sh` defaults to named
`compare_*` folders under the preservation root's `comparisons/` directory.
Comparison
sessions do not contain the canonical chapter or glitch records. Those records
belong to the media and remain in its sibling `.annotations` directory. A
session with one DV (`annotate_<STEM>/` under an explicit `--compare-dir`,
otherwise a new run folder) holds only the saved position and the key
reference, plus a player log when something failed or with `--debug`; nothing
in it needs keeping.

When an archival media collection is copied, moved, or backed up, copy its
relevant complete saved alignment sessions with it. Prefer a comparisons
directory within that collection's preservation metadata rather than leaving
the only copy in a general-purpose comparisons directory: an alignment belongs
to two captures, and keeping the session with their collection makes that
relationship discoverable in the future. Also copy each archival source's
sibling `.annotations` directory to retain editable chapter records and their
provenance.

This archival recommendation does not apply to a standalone MP4. An MP4 with
reviewed chapters embedded is self-contained and needs neither the alignment
session nor the annotations for playback or chapter-range extraction.

The authority order is therefore purpose-specific:

1. Before MPG review, `alignment.json` is evidence used to translate draft
   marks between independent captures.
2. After MPG review, `chapters_raw.tsv` is the editable chapter source of truth;
   `chapters.txt` is generated from it. These reviewed records supersede the
   alignment-derived draft positions.
3. For a particular finished MP4, its embedded chapters are the authoritative
   marks actually presented and extracted from that file. Keep the reviewed
   annotations if you may need to correct or reapply them to another output.

Deleting an alignment after review does not affect either the reviewed chapter
sidecars or chapters already embedded in a container. It only removes the
evidence and shortcut needed to reproduce or audit the original timeline
translation.

For example, after any intended trim, mark and review a Hi8 capture, then
encode it with chapter keyframes and embedded chapters:

```bash
dv/dv_annotate.sh capture.dv                      # or: capture.dv older_transfer.mpg
chapters/chapters.sh viewer-edit capture.dv
video_processing/batch_enhance_video.sh \
    --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac \
    --settings-in-name capture.dv
```

Choose `--source-type vhs` or `digital8` for those original recordings;
see [batch settings](../video_processing/README.md#batch-enhancing-tape-captures)
for quality, size and sound choices. To add chapters to a copy already made,
use `chapters/chapters.sh apply copy.mp4 capture.annotations/chapters.txt`.

## A DVD transfer on its own

A DVD transfer's `.mpg` keeps its chapters beside it, in `<stem>.annotations/`,
as a DV capture does: an MPEG program stream has no chapter track of its own.
Trim it first if you are going to
([`dvd_trim.sh`](../dvd_preservation/DVD_PRESERVATION_WORKFLOW.md#optional--trim-dead-lead-inlead-out)
writes `<stem>_trimmed.mpg`): the marks are kept on the file's own timeline.
With no DV capture to start from, the chapters come from one of two places.

**Marks of your own.** Watch the MPG and mark the chapters as you go:

```bash
chapters/chapters.sh viewer-edit --new tape_trimmed.mpg
```

The keys are those of [Add chapters to a video](#add-chapters-to-a-video), and
the marks are kept in `tape_trimmed.annotations/`. Nothing was seeded, so there
is nothing further to review: once the marks are right, use them in any of
these ways, each described under
[Extracting and sharing chapters from a DVD MPG](#extracting-and-sharing-chapters-from-a-dvd-mpg):

```bash
# Inspect the batch plan before encoding.
video_processing/batch_denoise_dvd_mpg.sh --dry-run \
    --output-dir /path/to/denoised /path/to/DVDs
```

After checking the plan, choose the operation you need:

```bash
# After checking the plan, encode with chapter keyframes and embedded chapters.
video_processing/batch_denoise_dvd_mpg.sh --yes \
    --output-dir /path/to/denoised /path/to/DVDs

# Or write them into a copy you have already made.
chapters/chapters.sh apply copy.mp4 tape_trimmed.annotations/chapters.txt

# Or cut one chapter out of the MPEG-2 itself.
dvd_preservation/extract_mpg_chapter_range.sh --from 'Picnic' --to 'Picnic' \
    tape_trimmed.mpg
```

`chapters.sh apply` moves an MPG's marks earlier by its audio lead-in, since a
copy made from the MPG starts at its first picture (see
[Applying chapters to an output video](#applying-chapters-to-an-output-video)).

**The disc's own chapters.** A disc authored with chapters carries them in
its ISO. The DVD workflow extracts them with the video
(`dvd_extract.sh`, which drops a recorder's fixed-interval grid), names them, and writes them into the encoded
copy with `dvd_add_chapters.sh`: see
[Step 4 — Add chapters](../dvd_preservation/DVD_PRESERVATION_WORKFLOW.md#step-4--add-chapters).
They are not kept in `<stem>.annotations/`, so the batch above does not use
them.

## A DVD transfer of a tape you also captured

When a tape has both a DV capture with chapters and a DVD transfer, the DV's
chapters can start the DVD's. The two captures do not share a timeline: the
DVD starts at a different moment, and the offset between them drifts and
steps along the recording. So each DV mark is moved by the pair's alignment at
its own position, then placed on the MPG's own pictures, and the set is
reviewed:

```bash
# 1. Align the two, if they have no alignment yet: the offset is found from
#    the sound and confirmed frame by frame; where the pictures drift apart
#    along the tape, nudge (z/x) and press S to save a point.
compare/dual_compare.sh tape_trimmed.mpg capture.dv

# 2. Seed the MPG's chapters from the DV's, through that alignment.
chapters/seed_mpg_chapters.sh capture.dv tape_trimmed.mpg

# 3. Place each mark on the MPG's own cut, or measure its offset there.
chapters/place_mpg_chapters.py tape_trimmed.mpg            # plan
chapters/place_mpg_chapters.py tape_trimmed.mpg --apply

# 4. Audit every MPG's marks, then review what the audit flags.
chapters/audit_translated_chapter_cuts.py /path/to/DVDs \
    --json /path/to/DVDs/mpg_chapter_cut_audit.json \
    --manual-tsv /path/to/DVDs/mpg_chapter_manual_review.tsv
chapters/review_translated_chapter_cuts.py \
    /path/to/DVDs/mpg_chapter_manual_review.tsv
```

`seed_mpg_chapters.sh` finds the alignment by itself: the one kept beside
either file (`<stem>.annotations/alignment.json`), else the comparison
session's from step 1; `--alignment FILE` names another. It leaves out marks
before the MPG's start or beyond its end -- a DVD can hold part of a tape --
and writes `chapter_seed_record.json` beside the MPG's chapters: which DV
chapters, which alignment, which stretch of the DV the MPG covers, and
`UNREVIEWED`. The review marks the set `REVIEWED`, and only then does
[`batch_denoise_dvd_mpg.sh`](../video_processing/batch_denoise_dvd_mpg.sh)
encode it.

Steps 3 and 4 are described in detail under [Placing translated MPG seeds
exactly](#placing-translated-mpg-seeds-exactly) and [Batch-checking translated
MPG seeds](#batch-checking-translated-mpg-seeds).

Never move the marks by one constant offset: independent captures start at
different points and their drift varies across the recording, so a single
number is wrong everywhere except where it was measured.

With no alignment, `seed_mpg_chapters.sh` copies the DV's times unchanged and
says so. That draft has the right titles in the right order, but each mark
needs moving onto the MPG in the viewer (`chapters/chapters.sh viewer-edit
tape_trimmed.mpg`, `m` moves the current mark) before the audit and review.

## Extracting and sharing chapters from a DVD MPG

An MPEG program stream has no dependable embedded-chapter representation for
this workflow. The sibling annotation directory is therefore the chapter
source of truth for the MPG, with the seed record when the chapters were
seeded from a DV capture:

```text
tape_trimmed.mpg
tape_trimmed.annotations/
├── chapters_raw.tsv
├── chapters.txt
└── chapter_seed_record.json   # seeded sets only
```

Once the MPG has its chapters -- marked on it
([A DVD transfer on its own](#a-dvd-transfer-on-its-own)), or seeded from a DV
capture and reviewed
([A DVD transfer of a tape you also captured](#a-dvd-transfer-of-a-tape-you-also-captured)):

```bash
# Extract an original MPEG-2 chapter. The start is GOP-rounded; the end is
# frame-exact by re-encoding only its short final GOP span.
dvd_preservation/extract_mpg_chapter_range.sh \
    --from 'Picnic' --to 'Picnic' \
    tape_trimmed.mpg
```

For a batch encode, inspect the plan first. A seeded set is encoded only once
its record says `REVIEWED`:

```bash
video_processing/batch_denoise_dvd_mpg.sh --dry-run \
    --output-dir /path/to/denoised \
    /path/to/DVDs
```

After checking the plan, encode and then extract the part to share:

```bash
video_processing/batch_denoise_dvd_mpg.sh --yes \
    --output-dir /path/to/denoised \
    /path/to/DVDs

# Cut out the part to share, without another video encode.
video_processing/extract_chapter_range.sh \
    --from 'Picnic' --to 'Picnic' \
    /path/to/denoised/tape_trimmed_balanced_60fps_crf23_mask8_TIMESTAMP.mp4
```

`batch_denoise_dvd_mpg.sh` encodes through `enhance_video.sh`, by default with
`balanced` denoising below 7 Mb/s and the lighter `dvd_hq` profile at or above
7 Mb/s, selected from the probed average rather than the filename, at native
resolution, field-rate bwdif output (about 59.94 fps), H.264 CRF 23, and AAC
audio; `--profile`, `--scale`, `--frame-rate`, `--crf` and `--mask` change
them for the whole batch. It passes the reviewed `chapters.txt` as
`--chapter-keyframes`, so those frames become H.264 keyframes during the
encode itself, and then embeds the same chapters in each MP4. Per-file
completion records make the batch resumable.

The profile uses `hqdn3d=1.5:2:1.5:1.5` at 60 fps, lighter than `balanced`, and
exists so the HQ DVD result can be compared directly with `balanced`. Forced
keyframes add no extra encoding pass and let the later MP4 extractor
stream-copy at or very near the reviewed marks. `batch_enhance_video.sh` does
the same for tape captures, through the same `lib/encoded_chapters.sh`.

`extract_mpg_chapter_range.sh` converts the reviewed player-relative MPG times
to the absolute PTS domain used by `dvd_trim.sh`; do not add the MPG container's
start-time offset manually. Its default `containing` start policy is lossless
but may retain part of the preceding chapter. Use `--start-policy previous` for
extra open-GOP decoder context or `--start-policy next` to exclude the
containing GOP while knowingly dropping its remaining wanted frames. Every
extract gets rebased sidecar chapters plus `trim_record.json` and
`extract_record.json` provenance.

## Maintenance and audit tools

The recursive reporting tools use the current directory when no directory is
given, so their common forms are simply `find_chaptered_videos.sh` and
`extract_chapters_from_videos.sh`. Pass a directory only to scan elsewhere.

- [`snap_chapters_to_frame.py`](snap_chapters_to_frame.py) aligns rounded
  timestamps to the video's frame boundaries. Use it when imported or edited
  marks have lost frame precision. Its default mode is a dry run.
- [`find_chaptered_videos.sh`](find_chaptered_videos.sh) answers “which files
  have chapters?”
- [`extract_chapters_from_videos.sh`](extract_chapters_from_videos.sh) answers
  “what are the chapter times and titles?” It refuses to replace an existing
  report unless `--force` is supplied.

## Annotation files and trimming

The canonical annotation directory may contain:

```text
<media_dir>/<stem>.annotations/
├── trim_record.json     # informational record written by dv_trim.sh
├── chapters_raw.tsv     # editable source of truth
├── chapters.txt         # generated OGM chapter file
└── glitches.tsv         # DV glitches recorded by dv_annotate.sh
```

Trim a DV before marking chapters. `dv_trim.sh` writes `trim_record.json` to
record the source, removed start/end time, and resulting duration. This record
is useful for auditing but is not used to rebase chapter timestamps: chapters
created afterward are already expressed on the final trimmed timeline.

`chapters_raw.tsv` is the only chapter file that should be edited. The review
and edit tools regenerate `chapters.txt` after changes.

## Applying chapters to an output video

Pass an existing MKV or MP4 to `chapters.sh apply` and it automatically uses
the sibling `<stem>.annotations` directory and modifies that video. No format
or directory option is needed:

```bash
chapters/chapters.sh apply finished-video.mp4
```

When passed a source DV or MPG instead, the script retains the enhancement
workflow: it finds matching MKV or MP4 files in the sibling `enhanced/`
directory. It is safe to run again after chapter corrections or after
generating a newer version. Use `--format` or `--enhanced-dir` only to resolve
an otherwise ambiguous or nonstandard target.

By default, marks from an MPG's annotations are moved earlier by its audio
lead-in to match an output that starts at the first picture. Use
`--keep-timeline` to apply those marks as written when the output preserves
the MPG's lead-in.

Leading and trailing whitespace is trimmed from chapter titles before they
are written, so MP4 and MKV store the same title.

The container determines the cost of applying chapters:

- MKV uses `mkvpropedit` to update chapters in place and is normally quick.
- MP4 uses MP4Box to create a replacement container. Audio and video are
  stream-copied without re-encoding, but the operation takes time proportional
  to file size and temporarily requires roughly another copy of the file in
  the same directory.

Use `chapters.sh apply --dry-run` to inspect the selected annotations and
target without modifying the video.

To apply only missing or changed chapters to a directory of distribution
videos, specify the target directory. The annotations root defaults to the
directory from which the command is run:

```bash
cd /path/to/capture-directory
chapters/hi8dv_batch_apply_chapters.sh --target-dir enhanced

# Or run from anywhere:
chapters/hi8dv_batch_apply_chapters.sh \
    --annotations-root /path/to/capture-directory \
    --target-dir /path/to/distribution-videos \
    --target-prefix hi8_
```

The batch command validates all mappings and chapter files before modifying
anything. It discovers both `.mp4` and `.mkv` targets without a format option,
including when both formats occur in one directory. Targets whose embedded
chapters already match are left alone; annotation sets without a target are
reported and skipped. When annotation stems overlap, such as a base capture
and its `_new_trim` revision, the longest matching stem owns the target. A
target prefix can exclude unrelated media sharing the output directory.

A target is also skipped, with the exact reason in the summary, when its
duration differs from the corresponding DV by more than 100 ms or its
annotation timeline extends beyond the target duration. The underlying `apply`
command performs the same DV/target duration check before changing any MKV or
MP4. Other application or validation failures stop the batch immediately and
report partial results.

## `snap_chapters_to_frame.py` — restoring frame-exact timestamps

### When to use it

Use this tool when chapter timestamps have been rounded to milliseconds and
you want them aligned to the video's frame boundaries. It reports proposed
changes without writing them; add `--apply` to make the changes.

### How snapping works

A mark made while viewing a DV frame should be close to a multiple of its
frame period: 1001/30000 seconds for NTSC DV. Rounding to milliseconds moves
that mark by at most 0.5 ms, compared with about 33.4 ms per frame. Snapping
to the nearest boundary removes that small timing error.

The snapped value also matches the frame timestamp mpv seeks to. This helps
keep the displayed chapter label consistent when jumping to a mark. The
viewer allows a small tolerance for marks that remain unsnapped.

### What it cannot determine

It cannot prove which frame was originally intended in the rare case where a
mark's true position was within ~0.5 ms of a frame boundary and truncation
tipped it into the neighbouring frame. There is no ground truth left to check
against.

Rows whose delta from the nearest frame boundary is larger than simple
millisecond truncation can explain are therefore flagged for manual review
rather than silently corrected. A large delta may mean the position was
interpolated from another capture and needs visual review.
`--flag-threshold-ms` sets that boundary,
defaulting to 5.0 ms.

## Auditing and repairing mark placement

A chapter mark normally sits on the first frame of a new scene, which makes it
measurable: find the nearest scene cut and report the distance.

```bash
# Does every mark land on its cut?
./chapters/check_chapter_alignment.py capture.dv

# What is actually near chapter 12?
./chapters/check_chapter_alignment.py capture.dv --explain 12

# Diagnostic: the raw cuts near one time, without reference to any chapter set
./chapters/libexec/cut_scan.py capture.dv 1682.75 --span 4
```

### Placing translated MPG seeds exactly

A seed translated through a handful of alignment points made by eye is only
as good as the interpolation between them, and the DV-to-MPG offset does not
interpolate: it holds for long stretches and steps by whole frames where one
playback dropped or repeated a picture. [`place_mpg_chapters.py`](place_mpg_chapters.py)
measures the offset instead and places each mark from evidence:

```bash
chapters/place_mpg_chapters.py /path/to/DVDs/tape.mpg               # plan
chapters/place_mpg_chapters.py /path/to/DVDs/tape.mpg --apply
```

It reads the seed record `seed_mpg_chapters.sh` wrote, finds the DV capture
beside the DV chapters it names, and scans the MPG once for every frame's
timestamp and scene score
(`--cache DIR` keeps that scan between the plan and the apply). Then, per
chapter:

- **cut** -- the DV mark sits on a cut, so the same cut is found in the MPG
  within twenty frames of the seeded position and the mark goes on that
  frame's own timestamp. When two cuts are within reach, the pictures choose.
- **offset** -- the DV mark is in continuous footage. The cuts on either side
  give the offset; when they disagree, every DV cut between them is matched to
  the MPG to find which side of the step the chapter is on, and if no cut
  settles it, the pictures at the two candidate positions do.
- **start** -- a first chapter at the DV's start names the MPG's start.

Every placement is checked against the pictures: the DV frames around the mark
are correlated with the MPG frames around the placed position, and the best
match has to be the placed frame. A placement the pictures contradict moves to
the cut they favour or goes to review; one they cannot see (a static scene, or
a dropout one capture repaired) is kept at a confidence the audit reports.

`chapter_placement.json` beside the chapters records the method, offset, cut
times, picture verdict and confidence of every mark, and the seed record's
`review_status` becomes `PLACED-UNRESOLVED` while any mark is left for review,
which keeps the DVD batch from encoding it.

Marks are placed on the MPG frame's exact timestamp in player time (its PTS
less the container's start), not on a `1/fps` grid counted from zero. On a
DVD program stream the pictures sit a fraction of a frame off that grid --
the audio starts first -- and a grid mark then shows the wrong picture in one
player or another. `retime_chapters.py` and `snap_chapters_to_frame.py` use
the same grid, so they accept placed marks and refuse the old grid marks as
off-frame.

### Batch-checking translated MPG seeds

After seeding MPG sidecars from aligned DV chapters, use the paired auditor to
remove cut-based placements from the manual-review queue:

```bash
chapters/audit_translated_chapter_cuts.py /path/to/DVDs \
    --json /path/to/DVDs/mpg_chapter_cut_audit.json \
    --manual-tsv /path/to/DVDs/mpg_chapter_manual_review.tsv
```

It discovers `.annotations/chapter_seed_record.json` files, reconstructs the
source chapter subset from each record's DV span, and refuses count or title
mismatches. A chapter is `verified-cut` when both marks sit on their detected
cuts as a player would show them: at the cut frame's own timestamp, up to half
a frame before it, or at most ~5 ms after it.

A player shows the first frame at or after a mark, so a mark further after the
timestamp shows the next frame, and a mark more than half a frame before it
lands on the previous picture of a 60 fps distribution copy.

A DV mark on a cut whose MPG mark is anywhere else near that cut is `off-cut`,
with the distance in frames, and goes to review; there is no wider acceptance,
because a class that quietly accepted marks one to four frames off is how a
whole collection's marks came to be late without anyone being told.

A DV non-cut mark that [`place_mpg_chapters.py`](place_mpg_chapters.py) placed
from a measured offset is `placed-non-cut` on the strength of its
`chapter_placement.json` row, provided the row still describes the marks on
file: a row whose placed mark differs from the current one (the set was
edited, restored from a backup, or re-seeded after placement) is withheld, the
mark goes to review, and the reason says what the record placed instead.

A first mark at the file's start is `boundary` and needs no one: there is
nothing to check it against and nowhere else for it to be. Nothing is changed
automatically. The manual TSV retains DV non-cut placements without a
placement record, off-cut marks, placements the pictures could not confirm,
genuinely displaced or missing MPG cuts, decode errors, and a deterministic
ten-percent control sample of verified marks.

A record it flags none of gets one `nothing-flagged` row instead, so that the
review below can record it.

A discovered seed record is audited only when its referenced MPG is beside
that exact `.annotations` directory. Relocated backup trees whose records still
point to live media are explicitly reported as skipped, preventing duplicate
scans and mixed review queues. A record is named by its path under the audited
directory, so two recordings with one stem in different directories stay
apart, and `review_translated_chapter_cuts.py --media-root` finds each one's
media under that same directory. When a DV source and same-stem derivatives are
beside its source annotations, the `.dv` file is preferred; otherwise the
source media still has to be unambiguous.

This is deliberately asymmetric: a DV non-cut mark cannot be validated from
scene detection, because it may intentionally label an activity within one
continuous take. Use `--sample-rate 0` to omit the control sample. The tool is
read-only and never rewrites either sidecar.

Cut times come from [`libexec/cut_scan.py`](libexec/cut_scan.py), which reads
each frame's own timestamp (`-copyts`) rather than assuming the seek landed
where it was asked: on an MPEG program stream a seek can land frames late,
and a cut time built from the landing point is late by the same amount.

Scene detection is batched by media file. Overlapping chapter windows are
merged, and all remaining independently sought windows for one video are
decoded by one ffmpeg process. The auditor therefore avoids both a complete
two-hour decode and thousands of short-lived per-chapter ffmpeg processes.
The console and JSON `scan_summary` report the number of media-level ffmpeg
invocations and merged windows used by each run. `--jobs` controls how many
media files are scanned concurrently.

Review and correct the remaining decisions directly against each MPG with:

```bash
chapters/review_translated_chapter_cuts.py \
    /path/to/DVDs/mpg_chapter_manual_review.tsv
```

The wrapper excludes rows retained merely as the ten-percent verification
sample unless `--include-samples` is given. For each MPG it prints the flagged
chapter numbers, current marks, detected-cut displacement, and reason, then
opens `chapters.sh viewer-edit` on the MPG. Select those numbers in the existing
chapter picker; inside mpv, frame-step with `,`/`.` and press `m` to move the
current mark immediately in the MPG's canonical sidecar. Close the picker when
that file's listed rows are settled and confirm completion in the terminal.

Confirmed files are recorded atomically in
`mpg_chapter_manual_review.progress.json`; rerunning skips them. Use
`--from MPG_STEM`, repeatable `--only MPG_STEM`, `--redo`, or `--dry-run` to
control a run. No intermediate MP4 is necessary: MPG chapter metadata remains
in its sibling `.annotations` directory, and the viewer edits that canonical
record directly. Applying embedded chapters is a later MP4-specific operation,
not part of MPG placement review.

Confirming a file also changes its sibling `chapter_seed_record.json` from
`UNREVIEWED` to `REVIEWED`, recording the completion timestamp, method, and
manual TSV. An MPG with nothing to inspect -- a `nothing-flagged` row, or
only control-sample rows left out -- is recorded complete and marked
`REVIEWED` without opening the viewer.

If completed review progress has not been reflected in the seed records,
synchronize those records without reopening the viewer:

```bash
chapters/review_translated_chapter_cuts.py /path/to/mpg_chapter_manual_review.tsv \
    --sync-reviewed-status
```

Synchronization updates every completed queue it can and reports incomplete or
invalid records as skipped; one unfinished MPG does not prevent repair of the
others. Interactive confirmation is saved to the progress file before the seed
record is updated, so a missing or damaged seed cannot discard completed review
work and can be repaired later with this command.

Marks are read from `<stem>.annotations/chapters_raw.tsv`; `--embedded` reads a
finished MP4's own chapter track instead. Distances are in frames, and negative
means the cut comes *before* the mark — the mark is late.

### Reading the result

**A mark does not have to sit on a cut.** Chapters routinely label a new
activity, participant, song, location or subsection *within* one continuous
take, and such a mark is correct while coinciding with no visual discontinuity
whatever. The tool measures proximity to cuts; it cannot judge why a mark is
where it is. Marks reported as not coinciding with a cut are **non-cut
placements**, not defects, and are worth reviewing only where cut alignment was
actually intended.

Build a visual review package when there is independent reason for concern —
a mark known to label a scene transition looks displaced, a detector candidate
sits very close and may be dropout recovery rather than a cut, a mark changed
unexpectedly between annotation versions, a shift or drift model has credible
evidence, or the chapter title and the surrounding footage disagree.

What the tool is genuinely good at is the systematic case, because a whole set
displaced or drifting has a cause outside anyone's editorial intent.

`no cut` means undetectable, not wrong. Continuous footage — one take of a song,
a game, a long walk — has no scene change between its chapters. A tape of
continuous action reports many such marks and may still be perfectly chaptered.

The summary names the pattern, because the three patterns need different
repairs:

| Diagnosis | Likely cause | Repair |
|---|---|---|
| every measurable mark is on its cut | — | none |
| no systematic timing error; chapters N… do not coincide with a cut | usually intentional placement within continuous footage; occasionally a slip | none, unless cut alignment was intended — then `retime_chapters.py --set N=TIME` |
| uniform shift of N frames | marks written **before** the media was trimmed: `dv_trim.sh` records the trim but does not move chapters | `retime_chapters.py --shift -N` |
| shift plus drift | missing frames or a difference between source clocks | `retime_chapters.py --snap` |

With drift, the gap between the marks and the media grows steadily along the
recording instead of staying constant. Frames may be missing relative to the
timeline used to make the marks, or those marks may come from a source with a
different clock. For example, a capture AVI's separate PCM audio stream
typically runs tens of parts per million short of its video clock.

These are the likely causes, not proven ones. The tool measures a pattern in
the distances; it cannot see why the pattern is there. Scene detection is
itself approximate, and a set of marks that were each placed a little late by
hand can imitate a uniform shift. Since the repairs modify every mark, confirm
the diagnosis on a few chapters with `--explain N` before applying one.

The shift case is the common one, and it is a workflow hazard rather than a
bug: chapters and trims are independent operations, and doing them in that
order leaves the marks late by exactly the number of frames removed from the
head.

Distinguishing the two causes of drift is worth the effort when it matters. If
frames are genuinely missing, the residual moves in whole-frame steps; a clock
difference produces a smooth fractional slope.
[`../dv/check_capture_alignment.py`](../dv/check_capture_alignment.py) settles
it directly by comparing the media against the capture it came from.

### Correcting

```bash
./chapters/retime_chapters.py capture.dv --shift -201        # plan only
./chapters/retime_chapters.py capture.dv --shift -201 --apply
./chapters/retime_chapters.py capture.dv --snap --apply
./chapters/retime_chapters.py capture.dv --set 1=0:00:00.000 --apply
```

Nothing is written without `--apply`; the default is a plan. Both
`chapters_raw.tsv` and `chapters.txt` are rewritten together, and each is
backed up as `<file>.pre_<reason>_<date>.bak` first — pass `--reason` to label
the backup for what you are doing.

Times are converted to whole frames on the media's own grid and back -- the
first picture's timestamp plus `n/fps`, which is zero-based on DV and a
fraction of a frame later on a DVD program stream -- and a set that is not
already frame-exact is refused rather than retimed, because retiming an
off-grid value would carry the error forward. Run
[`snap_chapters_to_frame.py`](snap_chapters_to_frame.py) first in that case;
it reads the same origin from the media beside the set. A mark before the
first picture is the file's start and is left there by both.

`--snap` moves each mark to its nearest cut, ignoring any cut further away than
`--max-snap` (default 1 s) so a mark is never dragged onto an unrelated scene.
Marks with no detectable cut, and a mark already at the start of the media, are
left alone — `--snap` cannot invent a boundary that the picture does not
contain.

These tools change annotation files only. The media is untouched until you run
`chapters.sh apply`.
