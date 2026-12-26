# DVD Preservation Workflow

A pipeline for extracting, preserving, and repairing DVD video content as
modern MP4/MKV files with proper chapter markers — built around
instructional DVDs and camcorder-tape-captured-to-DVD-recorder discs,
including discs with production defects (foreign-content splices, data
corruption).

---

## Scripts in this document

| Script | Version | Purpose |
|---|---|---|
| `dvd_extract.sh` | 1.0.0 | Extract MPEG-2 + chapter timestamps from a DVD/ISO |
| `dvd_repair_timestamps.sh` | 1.0.0 | Losslessly rebuild a timestamp-reset MPG as a playable MPG, without chapters |
| `dvd_trim.sh` | 1.0.0 | Losslessly trim dead lead-in/lead-out from an extracted MPG |
| `extract_mpg_boundary_frames.sh` | 1.0.0 | Extract frames around an approximate cut point to find exact trim boundaries |
| `edit_chapter_names.py` | 1.0.0 | Interactively reconcile/fix chapter names and timestamps (mpv-integrated) |
| `ocr_chapter_names.py` | — | OCR a DVD cover's chapter list into a names file |
| `extract_dvd_menu_labels.sh` | — | Build contact sheets and a transcription table for chapter labels rendered into DVD menu video |
| `dvd_rescue_encode.sh` | — | Re-encode + locate corruption regions on an already-flagged-bad MPG |
| `dvd_splice_scan.sh` | 1.0.0 | Screen for valid-but-wrong-content splice points (not data corruption) |
| `dvd_remove_segment.sh` | 1.0.0 | Cut marked bad region(s) out of a video and rejoin losslessly-in-effect |
| `dvd_transcode.sh` | 1.0.0 | Transcode an extracted MPG to progressive MP4, optionally filtered (no chapters) |
| `dvd_add_chapters.sh` | 1.0.0 | Add/fix chapter markers on any MKV, MP4, or raw MPG |
| `convert_chaptered_container.sh` | 1.0.0 | Bidirectional chaptered MKV↔MP4 remux, no re-encode |
| `dvd_provenance_check.sh` | — | Forensic provenance/structural-integrity report for a DVD-Video ISO |
| `dvd_provenance_audit.py` | — | Reproducible JSON and Markdown structural provenance inventory for a directory of DVD-Video ISOs |
| `dvd_fix_mpg_mtime.sh` | 1.0.0 | Set `.mpg` mtimes from their source ISO/VOB timestamps |
| `../chapters/extract_chapters_from_videos.sh` | — | Audit chapter markers across a directory tree of finished MP4/MKV files |
| `debug_ffmpeg_probe.sh` | — | Diagnose a slow/stalled `ffmpeg -i` probe (standalone diagnostic) |

---

## Dependencies

All but MP4Box are available via `apt` on Ubuntu 26.04. MP4Box comes from
[install_gpac.sh](../install_gpac.sh), which builds it from GPAC's source:

```bash
sudo apt install ffmpeg mkvtoolnix ogmtools lsdvd xxhash python3 \
                 python3-pil tesseract-ocr poppler-utils mpv udisks2 mediainfo \
                 build-essential pkg-config git zlib1g-dev
./install_gpac.sh    # from the repository's top folder
```

Not every script needs every package — each one runs its own dependency
pre-flight check and tells you exactly what's missing for the operation
you're requesting.

---

## Pipeline overview

```
DVD ISO
  │
  ▼
dvd_extract.sh                       (mounts ISO, picks title set, extracts)
  │  <name>.mpg                          lossless MPEG-2, interlaced
  │  <name>_title_NN_chapters.txt        OGM chapters, PTS offset embedded [not for a recorder's grid]
  │  <name>_lsdvd.py                     disc structure (for inspection)
  │
  ├─── if a multi-title VTS resets timestamps and players show only the
  │    final title: dvd_repair_timestamps.sh <name>.mpg (lossless, in-place)
  │
  ├─── optional: trim dead lead-in/lead-out ────────────────────────────────
  │      extract_mpg_boundary_frames.sh  (find the exact cut frame)
  │      dvd_trim.sh                     (lossless start trim, frame-exact end trim)
  │
  ▼
edit_chapter_names.py                (reconcile names list against actual
  │                                    chapter count; fix timestamps; mpv
  │                                    preview optional)          [if the disc's chapters were kept]
  │  <name>_title_NN_chapters_edited.txt
  │
  ├─── if disc has a known defect (corruption / foreign splice) ───────────
  │      dvd_rescue_encode.sh  or  dvd_splice_scan.sh       (diagnose)
  │      dvd_remove_segment.sh                              (cut + rejoin)
  │      edit_chapter_names.py --goto N, [o]ffset            (retime chapters
  │                                                            after the cut)
  │      finished rescue/cut MP4 → Step 4 directly (skip dvd_transcode.sh)
  │
  ├─── dvd_add_chapters.sh on the selected MPG (preview chapter placement)
  │
  ▼
dvd_transcode.sh                        (pure transcode -- NO chapter handling)
  │  <name>.mp4 / <name>.mkv
  │
  ▼
dvd_add_chapters.sh                   (inject chapters -- the only chapter
  │                                     injection tool in the pipeline)
  ▼
<name>.mp4 / <name>.mkv  (final, chaptered deliverables)
```

`dvd_add_chapters.sh` also works directly on the raw `.mpg` from
`dvd_extract.sh` — true stream copy, no re-encode — which makes it the
fastest way to preview chapter placement before committing to the slower
`dvd_transcode.sh` encode. See [Previewing chapter placement](#previewing-chapter-placement-before-encoding)
below.

---

## Step 1 — Extract from ISO

```bash
dvd_extract.sh 'The First Dance.iso'
```

**What it does:**

- Mounts the ISO (`udisksctl` first, no sudo; falls back to `sudo mount -o
  loop,ro` automatically if that fails or isn't available)
- Lists every title set's VOB segments with size, and runs an **unconditional,
  near-instant bitrate sanity check** on each VOB (catches a real defect class
  where a VOB's reported duration is simply wrong — e.g. ~192 Mbps implied
  bitrate vs. a ~10 Mbps DVD-spec ceiling — that produces **zero decode
  errors** and would otherwise go unnoticed)
- When multiple title sets are present, prompts which to extract (or
  auto-proceeds if only one exists); recommends a clean title set over the
  largest one if the largest fails either the bitrate check or an optional
  full `--check-corruption` decode pass
- Concatenates content VOBs via plain `cat` (byte-identical, no remux,
  preserves AC3) — menu (`_0.VOB`) segments are excluded — and stamps the
  result's mtime from the newest source VOB, not extraction time
- Keeps the disc's chapters: runs `lsdvd` for title count/duration/audio-language
  metadata, `dvdxchap` for one OGM chapter file per title, computes the
  chapter PTS offset (extracted MPG duration − lsdvd title duration) and
  writes it as `# CHAPTER_PTS_OFFSET=<seconds>` in the kept OGM file's
  header, and prunes chapter files down to the one matching the extracted
  title set. Without `ogmtools` or `lsdvd` it warns and still extracts the video
- Drops a DVD recorder's automatic chapter grid. A recorder marks a chapter
  every few minutes (often five) whatever was recorded, so marks that all fall
  the same whole number of minutes apart, within 0.75 s, say nothing about the
  content and their chapter file is deleted. A shorter first interval is
  allowed, since a recorder's count can run on from an earlier title. Authored
  chapters, and any irregular marks, are kept
- Resolves the real ffmpeg `0:a:N` audio-stream order against lsdvd's
  per-language StreamID, and prints ready-to-run `--audio-stream N` commands
  for `dvd_transcode.sh` per language, when a title has more than one audio
  stream
- Optionally (`--verify`, or answer "y" when prompted after extraction)
  decodes the full `.mpg` once and checks for data-corruption signatures

**Options:**

| Option | Effect |
|---|---|
| `-o, --output-dir DIR` | Output location (default: current directory) |
| `--virtual-title` | List logical DVD titles on the disc and prompt which title's IFO cell chain to extract; avoids appending other titles. Off by default |
| `--verify` | Full decode-and-discard pass after extraction, checking for corruption signatures |
| `--check-corruption` | On a multi-title-set disc, decode-check every title set *before* the selection prompt, not just the one chosen |

**Output files** (written to `<output_dir>`):

| File | Contents |
|---|---|
| `<name>.mpg` | Lossless MPEG-2 stream, interlaced |
| `<name>_title_NN_chapters.txt` | OGM chapter timestamps with embedded PTS offset; not written for a recorder's fixed-interval grid |
| `<name>_lsdvd.py` | Disc structure (Python dict, for inspection), when `lsdvd` can read the disc |

Re-running the same ISO overwrites the previous `.mpg`.

The examples below start with `The First Dance.mpg` and follow the optional
trim through to `The First Dance_trimmed.mpg`. Each command names its files
explicitly, so it can be run in a new terminal. If you skip trimming, use
`The First Dance.mpg` and corresponding output names instead. Replace these
example names with your actual files, including their paths if needed.

---

## Optional — Trim dead lead-in/lead-out

Discs captured on a DVD recorder often carry dead space at the start or end
(menu countdowns, blank leader, trailing black) that's worth cutting before
spending any more effort on the file. `dvd_trim.sh` does this losslessly
wherever possible, operating directly on the `.mpg` from Step 1.

**1. Find the exact cut frames:**

```bash
extract_mpg_boundary_frames.sh --center 0:08 'The First Dance.mpg'
```

Give it an approximate position (as seen scrubbing in mpv); it decodes every
frame in a window around that point to `/tmp/mpg_boundary_frames/` as PNGs
(each with its PTS burned in) plus `frames.tsv`, marking which frames are
keyframes. Inspect the PNGs and note the PTS of the first/last wanted frame.

**2. Trim:**

```bash
dvd_trim.sh --start 8.166733 --end 4360.025467 'The First Dance.mpg'
```

- `--start` is **GOP-rounded, not frame-exact** (DVD MPEG-2 uses long GOPs;
  a lossless cut can only land on a keyframe): it retains from the GOP
  containing the requested frame by default. `--start-previous-gop` /
  `--start-next-gop` shift by one GOP if the opening looks wrong.
- `--end` **is** frame-exact: the bulk of the file is stream-copied, only
  the short final span is re-encoded and spliced on, and the splice is
  verified against an independent keyframe scan.
- Output is `<stem>_trimmed.mpg`, alongside the untouched input — never an
  in-place rename.
- A full decode sanity check runs by default (`--skip-decode-check` to
  skip); discarded start/end segments are saved by default
  (`--no-save-trimmed` to suppress).
- Every trim writes `<output-stem>.annotations/trim_record.json` (here,
  `The First Dance_trimmed.annotations/trim_record.json`), recording
  requested vs. actual boundaries, which GOP was retained, and the frame
  offset between them.

**Trimming does not retime the extracted disc chapters.** If Step 1 kept the
disc's chapters, their timestamps still refer to the original title.
Complete the [retiming step](#if-you-trimmed-retime-the-disc-chapters) before
previewing or embedding them. Later examples name `The First Dance_trimmed.mpg`
explicitly so they continue with the trimmed video.

---

## Step 2 — Build the chapter names file

Only needed if Step 1 kept the disc's chapters (it drops a recorder's
fixed-interval grid). Two ways to get a starting
names list, then one tool to reconcile it against the disc's real chapter
count.

### Option A — Transcribe by hand

Read chapter titles off the DVD menu/cover and write one per line, in order,
to a plain-text file. This is the most reliable source but the slowest.

### Option B — OCR the cover

```bash
ocr_chapter_names.py cover.pdf --dump-preview preview.png
# inspect preview.png, adjust --crop/--columns until it tightly frames
# just the chapter list, then run for real:
ocr_chapter_names.py cover.pdf --crop 90,540,1700,2000 \
    --column-bounds 0,650,1190 -o names.txt
```

This is a **starting point, not a final answer** — it cannot know the actual
on-disc chapter order (which often doesn't match the cover's category
groupings), chapters omitted from the cover's summary list, or which line
corresponds to menu-only chapters before the figure content begins. Always
review the output by eye against the disc.

### Reconcile names against the real chapter count

A names list built from a cover or step-list image often has a different
count than the disc's actual chapters (unlisted breakaway figures,
demonstration interludes, duplicate marks, etc.). `edit_chapter_names.py`
walks the disc chapter-by-chapter against the queued names list and lets you
accept, edit, insert (real chapter / no matching name), or delete (queued
name / no matching chapter) at each step, with full undo.

For the first pass, make a working copy of the extracted chapter file. Keep
the original for reference; skip this copy step when resuming edits:

```bash
cp -i -- 'The First Dance_title_02_chapters.txt' \
    'The First Dance_trimmed_chapters.txt'
```

If trimming discarded whole chapters, edit this working OGM text before
opening the chapter editor. Remove each discarded `CHAPTERnn=` /
`CHAPTERnnNAME=` pair and renumber the retained pairs consecutively, preserving
the `# CHAPTER_PTS_OFFSET=` header. Do not shift discarded chapters onto
time zero or leave them beyond the trimmed end. A tail-only trim needs this
check too. Before opening the editor on a trimmed video, read the
[retiming instructions below](#if-you-trimmed-retime-the-disc-chapters),
especially the order of bulk shifts and individual corrections.

Now reconcile the names using the selected video and chapter file:

```bash
edit_chapter_names.py 'The First Dance_trimmed_chapters.txt' names.txt \
    --video 'The First Dance_trimmed.mpg'
```

`--video` launches mpv (paused, JSON IPC) and seeks it to each chapter's
real position as you step through, so you can see what's actually there
instead of trusting a timestamp blind. Step to the title-card frame and
press `T` to grab mpv's exact position as the chapter's corrected timestamp.

Output for this example: `The First Dance_trimmed_chapters_edited.txt` — fully
named, ready for the retiming and preview checks below (no `--names` needed).
Use the edited output's actual filename if you chose a different working copy.

### If you trimmed: retime the disc chapters

Skip this subsection if you kept the original MPG. Neither the chapter editor
nor `dvd_add_chapters.sh` reads `trim_record.json` to adjust chapter times.

A head trim makes retained chapters earlier by the actual elapsed material
removed, not necessarily the requested start of `8.166733`. Check the trim
record's retained GOP and `actual_start_secs`: this is a source presentation
timestamp (PTS), so it must be measured relative to the original picture's
timeline origin before treating it as elapsed material removed. The chapter
file's `# CHAPTER_PTS_OFFSET=` is a separate correction for the disc's lead-in.
Do not replace it with the negative trim start: `--offset` overrides that
header rather than adding to it.

Use the selected trimmed MPG to establish the chapter positions by content:

```bash
edit_chapter_names.py 'The First Dance_trimmed_chapters_edited.txt' \
    --video 'The First Dance_trimmed.mpg' --goto 1
```

Locate each retained chapter's title card or first wanted frame in mpv and
press `T` in the editor to take that position. The editor accounts for the
existing PTS header. For many retained chapters with one constant shift,
measure the difference between a matching scene's new time and its old
chapter position including the PTS header, then use `[o]ffset` to apply that
difference to the retained range **before** making individual `T` corrections.
A negative difference moves chapters earlier. Do not shift a mark that you
already corrected with `T`. Check the first, middle and last retained marks.

**Resuming and fixing later:** progress is saved after every single action
(no separate save step). Re-running against an already-complete file reopens
it for direct review — jump to any chapter, fix a name or timestamp, or
splice in a missed chapter with `[n]ew`:

```bash
edit_chapter_names.py 'The First Dance_trimmed_chapters_edited.txt' \
    --video 'The First Dance_trimmed.mpg' --goto 12
```

See `edit_chapter_names.py --help` for the full command reference
(accept/edit/insert/delete/time/offset/undo/jump/prev/new).

---

## Handling disc defects (corruption / foreign-content splices)

Some discs have production defects: a stretch of literally corrupted data,
or a clip of unrelated content spliced into the wrong title. These need
different detection tools because they produce different signals.

| Defect type | Symptom | Detection tool |
|---|---|---|
| Data corruption (broken AC3 frames, decode failures) | ffmpeg timestamp/decode errors; can confuse a player's seek logic entirely | `dvd_extract.sh --verify`, or `dvd_rescue_encode.sh` |
| Foreign content spliced in (valid data, wrong footage) | Decodes perfectly cleanly — no decode-error signal at all | `dvd_splice_scan.sh` |

### Data corruption: `dvd_rescue_encode.sh`

Only run this on an MPG that `dvd_extract.sh` has **already flagged** as
corrupt (via `--verify` or `--check-corruption`) — not as a general-purpose
checker. It re-encodes the whole file once (deinterlaced, full quality —
this output is typically *the* deliverable for that disc, since
`dvd_transcode.sh`'s normal profile system cannot get through a source this
damaged at all) while recording every region where decode-error signatures
appear:

```bash
dvd_rescue_encode.sh 'The First Dance_trimmed.mpg' \
    -o 'The First Dance_trimmed_scan.mp4' \
    --marks-file 'The First Dance_trimmed_corruption_marks.txt'
```

These explicit output options write `The First Dance_trimmed_scan.mp4` and
`The First Dance_trimmed_corruption_marks.txt` at the named paths. Without
these options, the scan goes under `~/VideoPreservation/non-ai/<run-id>/videos/`
and the marks under that run's `artifacts/corruption_marks.txt`.
The marks are directly usable with `dvd_remove_segment.sh --marks-file`.
**Every reported region is a candidate, not a measurement** — confirm each
one by eye in mpv, and scrub
*backward* from the reported start by at least the reported checkpoint gap,
since the true start can be earlier than reported by a variable amount.

### Foreign-content splice: `dvd_splice_scan.sh`

A clean splice of valid-but-wrong footage produces no decode errors at all,
so it needs a content signal instead of a data-integrity signal. This script
cross-checks ffmpeg scene-detection (visual cut) against an audio
zero-crossing-rate change (audio character change); a candidate is
**high-confidence** only when both signals fire close together in time —
a real choreography cut (new figure, same music) usually trips only one.

```bash
dvd_splice_scan.sh 'The First Dance_trimmed_scan.mp4'
```

This is a screening aid, not a detector — it narrows down where to look, it
does not confirm or rule out a defect. Confirm any candidate in mpv.

### Cutting the bad region out: `dvd_remove_segment.sh`

Takes a video and one or more `start end` regions to remove (typed on the
command line, loaded from a marks file, or marked interactively in mpv with
`[`/`]`), re-encodes the kept segments (frame-accurate, not keyframe-snapped),
and rejoins them:

```bash
# Using marks from dvd_rescue_encode.sh:
dvd_remove_segment.sh \
    --marks-file 'The First Dance_trimmed_corruption_marks.txt' \
    -o 'The First Dance_trimmed_scan_fixed.mp4' \
    'The First Dance_trimmed_scan.mp4'

# Or mark interactively in mpv (no marks file needed):
dvd_remove_segment.sh -o 'The First Dance_trimmed_scan_fixed.mp4' \
    'The First Dance_trimmed_scan.mp4'
```

This script expects its input to **already be known clean outside the
marked regions** — if ffmpeg reports a corruption signature anywhere during
a cut or the final join, it exits immediately rather than pushing through;
a hit means a cut point is too close to a bad region, or there's an unmarked
one. It does not and cannot confirm the *content* is gone (only that the
*data* is clean) — scrub every new join point in mpv before trusting the
result.

**After confirming the cut visually**, retime every chapter from the first
one after the cut onward using `edit_chapter_names.py --goto N`, `[o]ffset`,
entering the negative of the actual removed duration the script prints.

Review chapter timing against the finished file, for example:

```bash
edit_chapter_names.py 'The First Dance_trimmed_chapters_edited.txt' \
    --video 'The First Dance_trimmed_scan_fixed.mp4'
```

**The rescue/cut MP4 is already encoded. Skip Step 3 and go directly to
[Step 4](#step-4--add-chapters)** using `The First Dance_trimmed_scan_fixed.mp4`.
If no cuts were needed, use the checked `The First Dance_trimmed_scan.mp4`
instead. Do not send either finished copy through `dvd_transcode.sh` again.
With no chapters to keep, the visually checked MP4 is the deliverable.

### Previewing chapter placement before encoding

For the MPG route, if you are keeping disc chapters, check their reviewed
positions before committing to the full encode:

```bash
dvd_add_chapters.sh 'The First Dance_trimmed.mpg' \
    'The First Dance_trimmed_chapters_edited.txt'
```

This stream-copies video and transcodes audio to AAC in a chaptered MKV.
Open the reported MKV in mpv and step through chapters (`ENTER` next,
`SHIFT+ENTER` previous). Correct any misplaced marks in the editor and
repeat the preview before encoding. If there are no disc chapters to keep,
skip this check and Step 4.

---

## Step 3 — Encode

Follow this step for an MPG that still needs encoding. If the damaged-disc
route already produced a checked rescue/cut MP4, skip to Step 4.

Existing output files are refused unless you pass `--force`. To compare
profiles, choose a different `-o` filename for each. Use `--force` only when
you intend to replace the old copy, including any chapters added in Step 4.
Encoding and remuxing use temporary files beside the destination; the final
names are published only after the existing validation checks pass. Failed or
interrupted replacements leave the old copies intact. Completed files that
fail validation are retained with `.unverified` names in the new run's
`videos/` folder for inspection.

`dvd_transcode.sh` is a **pure transcoder** — it does not touch chapters at
all. Run `dvd_add_chapters.sh` afterward as a separate step.

### Default mode: transcode without filtering

With no processing options, `dvd_transcode.sh` converts the extracted MPG to an
MP4 at the source resolution, with the same defaults as `enhance_video.sh`.
Interlaced video is converted to field-rate progressive H.264 (about 59.94 fps,
`bwdif` mode 1) at CRF 20 with preset `slower`, and audio is transcoded to AAC
192k for broad playback compatibility. It applies no denoise, sharpening,
bottom mask, or scaling. `--mode0` gives about 29.97 fps instead:
one frame per field pair, a smaller file with less-smooth motion.

```bash
dvd_transcode.sh 'The First Dance_trimmed.mpg' \
    -o 'The First Dance_trimmed.mp4'
```

Use `--interlaced` to retain interlacing as genuine H.264 MBAFF
(`bff=1`/`tff=1`) and stream-copy the selected source audio. `--profile none`
and `--deinterlace` remain accepted as explicit descriptions of the defaults.

Output audio starts at the first presented video frame. A DVD recorder opens
its audio some tenths of a second before that frame (MP2 and AC-3 encoder
delay sits in the same lead), and the tool cuts a leading audio track there so
the rest stays aligned to the picture -- which needs the audio decoded.

A stream copy can only start on a packet boundary, so `--interlaced` on such a
source is refused with the remedy: add `--aac` to keep the interlaced video
and re-encode the audio.

The sanity checks after every encode, of the MP4 and of an MKV remux alike,
confirm that the audio starts at the first frame, that the container discards
the AAC encoder delay, and that the audio ends where the source's does, each
to one output picture (16.7 ms at 59.94 fps); audio may end one AAC block
later than that, the block the encoder pads its last one to, but never early
by more than a picture (`lib/av_sync_check.py`).

### `--profile`: filtered encode

| Source material | Profile |
|---|---|
| Digitally originated — DV, DVCAM, DVCPRO, never analog | `dv` |
| Camcorder tape captured to a DVD recorder (~4–5 Mbps) | `balanced` |
| VHS or heavy composite noise → DVD | `aggressive` |
| White ghost lines / ringing around dark edges | `halo` |

```bash
dvd_transcode.sh --profile dv 'The First Dance_trimmed.mpg' \
    -o 'The First Dance_trimmed.mp4'
```

Audio is transcoded to AAC 192k for the default mode and any named profile.
The script warns if the chosen profile looks mismatched against the probed
bitrate.

**Key options:**

| Option | Effect |
|---|---|
| `--scale N` | Lanczos upscale by integer factor (default: 1) |
| `--mode0` | Frame-rate progressive output (~29.97 fps) |
| `--mode1` | Field-rate progressive output (~59.94 fps); the default |
| `--mask N` | Black out bottom N pixels (head-switching noise); default: 8 with `balanced`, `aggressive` or `halo`, 0 with `none` or `dv` |
| `--sharpen` | Extra unsharp pass |
| `--audio-stream N` | Select source audio stream (0-based, ffmpeg packet order) — use the recommendation `dvd_extract.sh` printed |
| `--crf N` / `--preset NAME` | Quality/speed tradeoff (default: 20 / slower) |
| `-o FILE` | Explicit output path; the final extension is replaced with `.mp4` or `.mkv` |
| `--force` | Replace an existing requested output after encoding and validation succeed |
| `--mp4-only` / `--mkv-only` / `--both` | Select output containers; MP4 only is the default |
| `--test` | First 30 seconds only, for a quick check |

The examples explicitly write `The First Dance_trimmed.mp4` and its
`The First Dance_trimmed_enhance.log` beside the source. Without `-o`, the
default is `~/VideoPreservation/non-ai/<run-id>/videos/<name>.mp4`, with
`<name>_enhance.log` in the same directory. Always use the actual output path
printed by the successful run. Do not assume an MP4 beside the source came
from that run. The log records parameters, sizes, hashes and sanity checks.

---

## Step 4 — Add chapters

This step writes the disc's own chapters. For chapters you mark yourself on
the `.mpg`, or seed from a DV capture of the same tape, see
[the chapters guide](../chapters/README.md#start-here).

`dvd_add_chapters.sh` is the **only chapter-injection tool** in this
pipeline, used on the encoded output. Choose the command for the route you
took and use that run's actual output path.

### From Step 3: the transcoded MPG

This command matches Step 3's explicit `-o` path:

```bash
dvd_add_chapters.sh 'The First Dance_trimmed.mp4' \
    'The First Dance_trimmed_chapters_edited.txt'
```

### From the damaged-disc route: the finished rescue/cut MP4

Skip the command above. For a rescue followed by cuts, use the fixed MP4
below. If rescue needed no cuts, substitute `The First Dance_trimmed_scan.mp4`:

```bash
dvd_add_chapters.sh 'The First Dance_trimmed_scan_fixed.mp4' \
    'The First Dance_trimmed_chapters_edited.txt'
```

If you used a default run directory or another output path, substitute the
complete path reported by that run. Chapter injection does not encode video.

| Container | Behavior |
|---|---|
| MKV | `mkvpropedit` injects in-place — no remux, no quality loss, instant |
| MP4 | `MP4Box` remux required — defaults to overwriting the input in place (same-directory temp file, atomic rename, permissions restored); pass `-o` to write elsewhere instead |
| Raw `.mpg` | Stream-copies video, transcodes audio to AAC, remuxes to MKV with chapters — used for the preview before Step 3 |

`--names FILE` swaps in real titles by **position only** (line 1 →
chapter 1, etc.) when the chapter file's own names are still placeholders.
The chapter source can also be an ISO/mounted directory directly (the script
runs `dvdxchap`/`lsdvd` itself), though the OGM-file path above is the
normal case once `dvd_extract.sh` has already run.

The `# CHAPTER_PTS_OFFSET=` header is read and applied automatically; use
`--offset SECS` to override or supply one manually for files extracted
without recorded PTS offsets.

---

## Utility — Converting between chaptered MKV and MP4

`convert_chaptered_container.sh` remuxes a chaptered MKV to MP4, or a
chaptered MP4 to MKV, with no re-encoding of video or audio in either
direction. Direction is auto-detected from the input file's extension:

```bash
convert_chaptered_container.sh "The First Dance.mkv"   # -> .mp4
convert_chaptered_container.sh "The First Dance.mp4"   # -> .mkv
```

| Direction | Mechanism |
|---|---|
| MKV → MP4 | `ffmpeg -c copy` stream copy, then `MP4Box -chap` injects chapters |
| MP4 → MKV | `mkvmerge` remux — reads MP4 chapter atoms natively, no separate chapter-extraction step needed |

Before converting, it checks whether the input's chapters have real names
or are mark-only (placeholder text like a raw timestamp, or
`edit_chapter_names.py`'s `"Figure 1"`/`"Figure 2"` defaults) and prompts
for confirmation before proceeding if so — `--force` skips the prompt for
scripted/batch use. Never overwrites an existing output file; a collision
gets a timestamp suffix instead (`<stem>_20260623_143022.mkv`) rather than
clobbering what's already there.

Output includes a run log (`<output_stem>_convert.log`) recording the
conversion direction, chapter-name check result, and an XXH64 hash of the
finished file, matching the provenance convention used elsewhere in this
pipeline (`dvd_transcode.sh`, `dvd_add_chapters.sh`, etc).

---

## Upscaled copies

A copy upscaled by another tool, AI or otherwise, is an MKV or MP4 like any
other: add the disc's chapters to it with `dvd_add_chapters.sh`, or with
[`chapters/chapters.sh apply`](../chapters/README.md).

---

## Maintenance & diagnostics

### `dvd_provenance_audit.py`

Read-only collection audit that parses ISO-9660, UDF and DVD-Video navigation
structures directly from every ISO in a directory. It writes a detailed JSON
evidence record and a neutral Markdown inventory without inferring ownership,
source media, recorder model or capture history.

```bash
dvd_provenance_audit.py /path/to/DVD_ISOs
dvd_provenance_audit.py --timezone America/New_York /path/to/DVD_ISOs
```

Defaults to `DVD_PROVENANCE.json` and `DVD_PROVENANCE.md` in the input
directory. Use `--json` and `--markdown` to choose other locations. A separate
directory of same-stem MPEG companions can be selected with `--companion-dir`.
The generated JSON can be passed to `extract_dvd_menu_labels.sh --audit-file`
when automatic five-minute chapter grids should be omitted from menu-label
work.

The audit records authoring identifiers, embedded timestamps, filesystem
paths, PGC/program durations, cell-sector reuse, chapter-pattern
classification, stream headers and optional companion-MPEG comparisons.
Authoring identifiers describe the final filesystem-writing implementation,
not the complete history of a recording.

### `dvd_provenance_check.sh`

Standalone forensic tool, run on a disc ISO directly — not part of the
normal extraction/encode flow. Mounts the ISO (same `udisksctl`-first,
`sudo mount` fallback approach as `dvd_extract.sh`), gathers
provenance and structural-integrity evidence into one report, then
unmounts and cleans up.

```bash
dvd_provenance_check.sh /path/to/disc.iso
```

Checks include:

- `strings`/`xxd` on `VIDEO_RM.IFO` (DVD-VR sibling directory, if present)
  for manufacturer and disc-label fragments embedded as plain ASCII in an
  otherwise binary file — e.g. a `FUNAI` manufacturer string and an
  embedded date-range label, found this way on one disc
- `cmp` between each `.IFO` and its `.BUP` backup copy, to tell whether
  corruption was baked in at finalization time (both copies agree) or is
  damage to one copy only
- `lsdvd -v` and `dvdbackup -I` as two independently-parsed structural
  summaries, cross-checked against each other
- `ffprobe` against the title-set IFO, run as a **documented expected
  failure** on a disc with Cell Address Table corruption that DVD-aware
  tools tolerate but generic demuxers reject outright — useful for
  knowing which tools are safe to rely on for sanity-checking a similarly
  damaged disc
- Optional (`DVD_CHECK_TITLES="1 3"`) byte-level `md5sum` comparison of
  two extracted titles, to confirm a duplicate-title artifact rather than
  separately recorded content
- GOP timecode continuity across split `VTS_01_*.VOB` files, to confirm
  one uninterrupted recording session rather than a multi-splice

Report is written to the current directory as
`<ISO_basename>_<timestamp>.log`, independent of the ISO's own location.
Missing analysis tools are skipped with a warning rather than aborting
the whole run; only the mount step itself is treated as fatal on failure.

### `dvd_fix_mpg_mtime.sh`

Sets an extracted MPG's file modification time (mtime) to the newest content
VOB timestamp on its source disc, matching `dvd_extract.sh`'s behavior.
Use it for MPGs extracted by another tool.

It reads the ISO directly without mounting it. If Python 3 or the embedded
ISO9660 parser cannot handle the disc, it falls back to `isoinfo -l`, which
provides only a date; the time is then midnight local time.

```bash
dvd_fix_mpg_mtime.sh *.ISO          # touches <stem>.mpg and <stem>_*.mpg
dvd_fix_mpg_mtime.sh --dry-run *.ISO   # preview without touching anything
```

`--set-iso-mtime` additionally sets the `.ISO` file's own mtime to the
ISO9660 Primary Volume Descriptor's Creation Date (disc authoring time, a
distinct piece of information from VOB recording time) — off by default,
and skipped with a warning on discs whose PVD date was never written.

### `../chapters/extract_chapters_from_videos.sh`

Walks a directory tree and builds one combined text report listing the
chapter markers (timestamp + title) found in every `.mp4`/`.m4v`/`.mkv`
file, via `mediainfo --Full`. Useful for auditing a finished archive —
files with no chapter menu are still listed, with a note saying so, so the
report doubles as a completeness check.

```bash
../chapters/extract_chapters_from_videos.sh -o chapters_report.txt archive/
```

`-s` sorts each directory's file blocks by a numeric suffix in the filename
(e.g. tape IDs like `VV160`) instead of alphabetically; `-S PATTERN` supplies
a custom regex for that suffix instead of the built-in auto-detect pattern.

### `debug_ffmpeg_probe.sh`

Standalone tool, not part of the normal pipeline flow. Diagnoses a
slow/stalled `ffmpeg -i <file>` probe (the same lightweight call
`dvd_extract.sh` uses to resolve audio-stream order) by sampling the
process's actual OS-level state — distinguishing disk/IO wait from genuine
computation from merely being scheduled — rather than trusting potentially
ambiguous terminal output.

```bash
debug_ffmpeg_probe.sh <already_extracted_file.mpg> [timeout_seconds]
```

Read-only; never modifies the file being probed. Use this if `dvd_extract.sh`'s
own audio-stream probe ever seems to hang.

---

## Output file compatibility

| Format | Playback | Chapter editing |
|---|---|---|
| MP4 (H.264 + AC3/AAC) | Native on all major platforms | `MP4Box` remux required |
| MKV (H.264 + AC3/AAC) | Needs VLC/Infuse-class player | `mkvpropedit` in-place, instant |

MP4 for general distribution; MKV for archive copies and ongoing chapter
editing.

---

## Troubleshooting

**Chapters land slightly early or late**

`dvd_extract.sh` embeds a PTS offset in the OGM header;
`dvd_add_chapters.sh` reads and applies it automatically. For files
whose chapter files lack a recorded PTS offset, use `dvd_add_chapters.sh --offset
<seconds>`.

**A region looks corrupt but `dvd_rescue_encode.sh` found nothing**

That script only catches **data** corruption (decode errors). A clean splice
of valid-but-wrong content produces no decode errors at all — use
`dvd_splice_scan.sh` instead.

**`mpv` options used in a script don't seem to exist / behave unexpectedly**

mpv options vary significantly by version. Before relying on any specific
mpv command-line option mentioned in these scripts or this document, run
`mpv --list-options` and confirm the option is actually present in your
installed version.

**`MP4Box` not found**

The binary is `MP4Box` (capital M, capital B), from GPAC. Ubuntu 26.04 has
no gpac package; build and install it from the repository's top folder:

```bash
./install_gpac.sh
which MP4Box
```

**Audio stream selection on a multi-audio disc**

ffmpeg's `0:a:N` order (packet order) is not always the same as lsdvd's or
mediainfo's language/StreamID order. `dvd_extract.sh` resolves
this automatically once extraction finishes and prints ready-to-run
`--audio-stream N` commands per language. Don't guess — confirm with
`ffmpeg -i <file>` (one `Stream #0:N[0x8X]` line per audio stream, in
ffmpeg's own order) if extraction couldn't resolve it automatically.
