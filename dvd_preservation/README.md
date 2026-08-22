# DVD Preservation

Tools for getting content off a DVD or ISO and into a form worth keeping:
extraction, timestamp and structural repair, trimming, segment removal, and
transcoding.

An **ISO image** is a file holding a disc's filesystem and contents.
**Extraction** copies the disc's existing video out; **transcoding** encodes
it again in another format or with different settings. A **remux** instead
changes the file container without re-encoding picture or sound. See
[video terms](../docs/video-terms.md) for these and other terms below.

## Save a DVD

Copy the disc to an ISO image, or mount it, then extract its video:

```bash
dvd_preservation/dvd_extract.sh disc.iso
```

This writes the disc's video as an MPEG-2 `.mpg` beside the ISO, without
re-encoding (`-o DIR` puts it elsewhere), with the disc's chapter marks
unless they are a recorder's automatic fixed-interval grid. The
[DVD preservation workflow](DVD_PRESERVATION_WORKFLOW.md) goes on from there:
trimming, repairs, chapter names, and copies to watch and share. [`dvd_authoring/`](../dvd_authoring/README.md) makes new DVDs.

## About this file

Each tool's `--help` covers usage, options, and examples. This file holds the
longer explanations — why a tool works the way it does, what was tried and
rejected, and what was verified empirically — so that material stays available
without making `--help` unreadable.

## Which tool to use

Find what you are doing; each table lists the tools for it. Run any tool with
`--help` for its full interface.

### Save a disc

| To | Use |
|---|---|
| Copy the video off a DVD or ISO, without re-encoding | `dvd_extract.sh`, which keeps the disc's chapter marks but drops a recorder's fixed-interval grid |
| Find the exact frames to cut at | `extract_mpg_boundary_frames.sh` |
| Cut dead lead-in and lead-out off the MPG | `dvd_trim.sh`, stream-copying wherever it can |
| Make a copy to watch or share | `dvd_transcode.sh` |

### A damaged or spliced disc

| To | Use |
|---|---|
| Make an MPG whose timestamps reset partway seekable and playable | `dvd_repair_timestamps.sh` |
| Re-encode a corrupt MPG and record where decode errors occur | `dvd_rescue_encode.sh` |
| Find places where another recording was spliced in | `dvd_splice_scan.sh` ([below](#dvd_splice_scansh--screening-for-spliced-in-content)) |
| Cut damaged or spliced stretches out of an MP4 copy and rejoin the rest | `dvd_remove_segment.sh` |

### Chapters

For chapters you mark yourself, or start from a DV capture of the same tape,
see the [chapters guide](../chapters/README.md#start-here).

| To | Use |
|---|---|
| Write the disc's chapters into a copy, or preview them on the raw MPG | `dvd_add_chapters.sh` |
| Name the chapters from a photo or PDF of the cover's list | `ocr_chapter_names.py` |
| Name them from the disc's own menus | `extract_dvd_menu_labels.sh` |
| Match a list of names to the disc's chapters | `edit_chapter_names.py` |
| Cut reviewed chapters out of the MPG itself | `extract_mpg_chapter_range.sh` |
| Change a chaptered copy between MKV and MP4 | `convert_chaptered_container.sh` |

### Where a copy came from

| To | Use |
|---|---|
| Write a provenance and structure report for one ISO | `dvd_provenance_check.sh` |
| Inventory the provenance of a whole collection of ISOs | `dvd_provenance_audit.py` |
| Set an extracted MPG's modification time from its source disc | `dvd_fix_mpg_mtime.sh` |

### When something goes wrong

| To | Use |
|---|---|
| See why ffmpeg is slow or stalls reading a file | `debug_ffmpeg_probe.sh` |

### Helpers the tools run for you

`dvd_audio_timing.py`, `dvd_best_effort_trim.py`, `dvd_boundary_repair.py`,
`dvd_extraction_scope.py`, `dvd_staged_output.py` and `dvd_video_bit_repair.py`
are run by the tools above -- `dvd_extract.sh`, `dvd_trim.sh`,
`dvd_repair_timestamps.sh` and `extract_mpg_chapter_range.sh` -- so you do not
need to run them yourself.

---

## `dvd_splice_scan.sh` — screening for spliced-in content

### The problem this solves is not corruption

The `CORRUPTION_PATTERNS` mechanism used by `dvd_extract.sh`,
`dvd_transcode.sh`, and `dvd_remove_segment.sh` finds places where the **data**
is broken: decode errors, bad timestamps. A clean splice of valid-but-wrong
footage — a few seconds of a different programme spliced into a DVD title
during original mastering — decodes perfectly. There is nothing for a
decode-error scan to catch.

This was confirmed on a real disc: a decode-error scan missed a known,
confirmed splice entirely, while flagging an unrelated and lower-impact glitch
elsewhere in the same file.

Finding "valid video, wrong content" needs a **content** signal, not a
data-integrity signal.

### Why two signals, and why both must agree

**Visual.** ffmpeg's scene detection (`select='gt(scene,N)')` flags frames where
the picture changes abruptly. It catches real splice points, but it also fires
on ordinary content — a camera angle change, a new segment starting — which
happens constantly in edited video and is not a defect.

**Audio.** The script measures `Zero_crossings_rate` per time window via
`astats`, as a cheap proxy for the audio's dominant pitch and spectral
character. Different music — a different track, tempo, or instrumentation — has
a different zero-crossing rate. Synthetic test tones confirmed this
distinguishes different audio content cleanly and sharply.

An ordinary edit between segments usually trips only **one** of these: the
camera angle changes while the same music keeps playing, or the music reaches a
natural phrase boundary while the camera holds still. A genuine splice to
different content tends to trip **both at once**, because the wrong clip brings
its own picture and its own audio at the same instant.

So a timestamp is reported as HIGH-CONFIDENCE only when both signals fire
within `--match-window` of each other. Lower-confidence single-signal hits are
reported separately, for the case where the high-confidence list comes up
empty.

### FFmpeg compatibility

The audio check uses zero-crossing rate so it can run on FFmpeg 4.4.2.
The frequency-domain `aspectralstats` filter requires FFmpeg 5.0 or later.

### Calibrating `--audio-ratio`

The default of `3.0` is calibrated against real music-heavy material, where
ordinary phrase-to-phrase variation turned out to be much larger than synthetic
test tones suggested. A genuine splice to different content produced roughly a
15–20× swing on a real source, so 3.0 has substantial room to spare without
tripping on normal musical variation. A floor of 3.0 is enforced regardless of
what is passed.

### It is a screening tool, not a detector

It narrows a long video to a short list of timestamps worth checking by eye in
mpv, instead of scrubbing the whole file cold. It will not catch every defect,
and it will produce false positives. Both signals are heuristics, not ground
truth — ffmpeg's scene detection in particular is widely reported as unreliable
in isolation, which is exactly why this tool never relies on it alone.

---

## `dvd_remove_segment.sh` — cutting damaged regions out

### What the input should be

Some DVD authoring defects splice a chunk of unrelated video into an otherwise
normal title — a different clip's footage and audio appearing for a stretch,
then cutting back — or otherwise corrupt a stretch of the disc. This shows up
as timestamp and decode warnings (non-monotonic DTS, decode errors) whenever
the source is decoded or transcoded.

A source damaged enough to confuse a player's own seek and timestamp logic —
mpv jumping forward several minutes, VLC crashing — often cannot be marked
directly. Use `dvd_extract.sh` and `dvd_transcode.sh` first to produce a
deinterlaced, freshly-timestamped MP4 scan copy, which is what this tool
expects as input.

### Why every cut re-encodes

Everything between consecutive cuts is re-encoded out separately, then all the
kept pieces are joined with ffmpeg's concat **filter**, re-encoding across each
join, into one continuous file.

The consequence is worth stating explicitly: because the cuts are
frame-accurate rather than keyframe-snapped, `cut_start` and `cut_end` do
**not** need the safety margin a stream-copy-based cut would require. Mark them
right at the edges of the bad content.

Set `--crf` to match the CRF the input was itself encoded at, so that removing
a bad region does not also quietly reduce quality everywhere else.

### Interactive marking

Omit the cut arguments to mark regions interactively in mpv, in one viewing
session for as many regions as needed:

| Key | Action |
|---|---|
| `i` | Mark `cut_start` (in point) at the current position |
| `o` | Mark `cut_end` (out point), completing the pair |
| `c` | Clear the in-progress mark |
| `d` | Delete the most recently completed pair, to redo it |
| `g` / `G` | Jump back to the in-progress region's start/end mark |
| `PgUp` / `PgDn` | Jump to the next/previous `--candidates` entry |
| `h` | Toggle the reminder and the list of marked pairs |

Mark as many pairs as needed in the one pass, then quit to hand them all back.

`--candidates` is for **navigation only**. It does not mark, confirm, or skip
anything on its own — it only moves the playhead. You still look at each spot
and decide by marking `i`/`o` yourself, so there is no separate review pass:
deciding and marking happen in the same sitting.

`--candidate-lead` seeks a few seconds before each candidate's reported start,
because a candidates file's reported start can itself be imprecise — see
`dvd_rescue_encode.sh`'s checkpoint-gap behaviour. Treat where you land as a
place to scrub from, not as the exact edge.

### Recovering from a failed run

Every interactive marking session is written to `<input_stem>_marks.txt`
immediately after mpv exits, **before any cutting starts**, so marking is never
lost even if something later fails.

If the run fails after that point, the kept segments already cut are left on
disk and their paths printed, rather than being deleted. Re-run with
`--marks-file <input_stem>_marks.txt` to resume without re-marking.

Cutting itself currently restarts from the beginning: the kept segments left
behind are preserved, but are not yet fed back in automatically.

### Corruption policy: stop, do not continue

This tool expects its input to be known clean outside the marked regions —
typically `dvd_rescue_encode.sh`'s output, with the marked regions being
exactly the bad spots that scan found.

If ffmpeg reports a decode or timestamp corruption signature **anywhere**
during a cut or the final join, the script exits immediately and non-zero
rather than warning and continuing. A hit means either a cut point is still too
close to a bad region, or there is an unmarked bad region the tool was never
told about. Either way the fix is to re-scan or re-mark, not to push forward
and hope.

Already-cut kept segments are preserved, so a restart after fixing the marks
does not redo work that already succeeded.

### What the checks cannot tell you

The automated checks catch **data** corruption — decode failures, timestamp
errors — on each cut segment and on the rejoined file. They do not and cannot
confirm that the unwanted content is actually gone, because wrong content is
perfectly valid data.

"No corruption signatures found" is not a substitute for scrubbing across every
new join point yourself and confirming each cuts straight from good content to
good content, with nothing in between.

### Shifting chapters afterwards

After confirming every cut visually, chapter timestamps from the first chapter
after **each** removed region onward need to shift earlier by the cumulative
removed duration up to that point. The script prints the removed duration for
each cut.

Apply each shift with `edit_chapter_names.py`:

```
edit_chapter_names.py <chapters_file> <names_file> -o <chapters_edited.txt> \
    --goto <first chapter after the cut> --video <output>
> o
```

Press Enter to accept the default range, then enter the negative
removed-duration value the script reported.

---

## `dvd_fix_mpg_mtime.sh` — giving an extraction its disc's timestamp

`dvd_extract.sh` stamps each `.mpg` it extracts with its source VOBs' mtime.
This tool gives the same mtime to an `.mpg` extracted some other way.

### Why it parses the ISO directly

It reads the ISO with a self-contained embedded Python parser
(`iso9660_parse`): no mounting, no extraction, no third-party archive-format
reader, and no `udisksctl`, `sudo`, or loop device to clean up afterwards.

### Why every VOB is scanned, not a representative one

Every content VOB is scanned and the newest timestamp wins, matching
`dvd_extract.sh`'s own max-across-all-VOBs rule. One representative file per
title set is not enough: third-party ISO tools can leave per-file mtimes
slightly non-uniform even within a single VTS.

A synthetic disc reproducing that case — `VTS_01_0.IFO` and `VTS_01_1.VOB`
sharing one timestamp, `VTS_01_2.VOB` written fifteen minutes later — confirmed
that a representative-file proxy reports the earlier time and silently misses
the later VOB.

### The `isoinfo` fallback is deliberately second-best

`isoinfo -l` is a last resort for when python3 is unavailable or the embedded
parser cannot handle a disc, such as one with no plain ISO9660 root at the
expected location. Its directory listing prints VOB dates as `Mon DD YYYY` with
no time of day, even for a file dated the day the ISO was built. A `.mpg`
touched through that path therefore gets midnight local time on the VOB's
recorded date.

That is far better than the extraction run time and is enough for chronological
sorting, but it is not the second-exact match the embedded parser achieves.
`genisoimage` is therefore optional, not required.

### `.mpg` matching

For a given ISO stem such as `19960525_19961117`, the tool matches
`<stem>.mpg` plus any `<stem>_*.mpg` in the same directory, so a trimmed
derivative like `19960525_19961117_trimmed.mpg` inherits the same source mtime
as the file it was trimmed from.

The underscore before the suffix is required, matching the naming convention
used throughout this archive, so the pattern cannot accidentally match an
unrelated ISO stem that merely starts with the same digits.
