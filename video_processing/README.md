# Video Processing

Tools that turn captures into copies to watch and share, without AI: FFmpeg
deinterlacing and cleanup, chapters embedded, and daily compilations from
camcorder clips.

Run examples from the repository root after the
[installation steps](../README.md#getting-started). Existing videos can stay
where they are; pass their paths directly. Start with
[an existing file](#start-with-an-existing-video),
[a Hi8, Digital8 or VHS capture saved as DV](#make-a-copy-to-watch-or-share), or
[AVCHD camcorder clips](#ingesting-an-avchd-camcorder).

## Start with an existing video

For an MP4, MKV or other video file, inspect it first:

```bash
ffprobe -hide_banner "/path/to/video.mkv"
```

This reports its video and audio streams (the picture and sound tracks),
dimensions, frame rate and duration.

Standard dynamic range (SDR) uses conventional brightness and contrast; VHS,
DV and DVD video are SDR. It describes brightness range, not resolution:
a high-definition (HD) or 4K video can also be SDR.
High dynamic range (HDR) formats, such as HDR10, HLG and Dolby Vision,
can represent a wider brightness range. These commands do not convert HDR
brightness and colours for SDR playback; that conversion is called
**tone mapping**.

For an SDR source, make a widely playable MP4 using H.264 video compression
and AAC stereo audio:

```bash
video_processing/encode_distribution_copy.sh --aac "/path/to/video.mkv"
```

Read the summary and enter `y` to proceed. At the default CRF 20 (the
compression-quality setting, [explained below](#choose-quality-and-file-size-with---crf)),
the result is `/path/to/video_crf20.mp4`, beside the source.
The source is kept, and an existing output is refused. To choose another
destination, give its filename after the input; its parent directory must
already exist.

The encoder preserves source colour metadata: labels telling a player how to
interpret the colours, including BT.709 for high-definition (HD) video.
Missing labels stay unspecified. `--smpte170m` overrides those labels for
material known to use the NTSC standard-definition (SD) colour standard;
changing labels does not convert the colours. An RGB source, such as frames
from an image sequence, has to be converted for H.264: the encoder uses the
BT.709 conversion for video at least 1280 pixels wide or more than 576 lines
high, and SMPTE 170M for smaller video, and labels the result to match.
`--aac` makes a stereo AAC track; leave it out to copy compatible audio and
preserve its channel layout where timing permits.

After the command reports success, inspect and watch the result:

```bash
ffprobe -hide_banner "/path/to/video_crf20.mp4"
mpv "/path/to/video_crf20.mp4"
```

Check the picture's shape, colours, motion and sound alignment near the
beginning and end. The encoder checks frame counts, aspect ratio (the
picture's displayed width relative to its height) and audio timing; visual
review checks whether the result suits your footage. This compatibility
encode does not denoise or deinterlace the picture. For those
changes, use the enhancement steps below. To add chapters instead, follow
[the chapter guide](../chapters/README.md#add-chapters-to-a-video).

## Enhance an existing video

A cleanup **profile** is a set of filters that reduce picture noise and the
square blocks that heavy compression leaves. Each profile is tuned for one
kind of source. On the wrong source it can soften real detail or leave noise
behind, so choose one by where the video came from, then compare a preview
with an unfiltered one. The profiles are for [SDR](#start-with-an-existing-video)
video.

### Choose a cleanup profile

The `ffprobe` output from [the section above](#start-with-an-existing-video)
shows what you need: the video codec on the `Video:` line, and the file's
overall bitrate at the end of the `Duration:` line, such as
`bitrate: 4823 kb/s`.

| What the video is | What to look for | Profile | Why |
|---|---|---|---|
| A Hi8 or Video8 tape captured as DV through a Digital8 camcorder | `dvvideo`, from an analog tape | `hi8dv` | Moderate noise reduction for tape grain. |
| A VHS tape captured as DV through a camcorder's S-Video passthrough | `dvvideo`, captured over S-Video | `vhsdv` | Stronger colour-noise reduction for VHS colour noise. |
| A VHS tape captured as DV through a camcorder's composite passthrough | `dvvideo`, captured over composite | `vhsdv_composite` | As `vhsdv`, with more colour-noise reduction for the dot crawl and colour fringing a composite connection adds. |
| A native Digital8 or MiniDV recording, or a DVD of one | `dvvideo`, or `mpeg2video` when you know the camera was digital | `dv` | Lighter noise reduction, suited to a clean digital original. |
| A tape copied to DVD by a DVD recorder | `mpeg2video`, below 7000 kb/s (often 4000–5000) | `balanced` | Moderate noise reduction. |
| A tape copied to DVD at a high-quality setting | `mpeg2video`, 7000 kb/s or more | `dvd_hq` | Little blocking at this bitrate, so lighter noise reduction than `balanced`, which keeps more real detail. |
| A very noisy DVD transfer, one made through a composite connection, or a long-play DVD setting | noise still visible with `balanced`, or a low bitrate | `aggressive` | Stronger noise reduction. |
| A lossless capture from the [Hauppauge path](../capture/Video_Capture.md#hauppauge-usb-capture) | `ffv1` in an MKV | `dvd_hq`, as a starting point | No profile is tuned for lossless captures, and `dvd_hq` has the lightest noise reduction of the cleanup profiles. |
| Any video with white ghost lines or ringing around dark edges | seen on playback | `halo` | Heavy noise reduction that suppresses ringing, and no sharpening, which would bring it back. |
| A clean digital recording: a phone, an AVCHD or other HD camera, or a finished video | `h264` or `hevc`, often HD | don't enhance | Filters made for tape noise only soften it. Make a [compatibility copy](#start-with-an-existing-video) instead. |

`ffprobe` reports `dvvideo` for every DV capture, analog or digital, so choose
among the first four rows by what was originally recorded on the tape and how
it was connected ([why](#choose-by-the-original-tape-not-the-dv-extension)).
The [viewing-copy commands for DV captures](#choose-by-the-original-tape-not-the-dv-extension)
give each one's bottom mask, and
[noise reduction for DV captures](#if-you-also-want-noise-reduction-and-sharpening)
shows a profile added to them. Without `--profile`, `enhance_video.sh`
applies no cleanup. `enhance_video.sh --help` describes every profile.

### Preview and compare

For example, for a DVD-recorder MPG that `ffprobe` reports at about
4800 kb/s, preview up to 30 seconds with `balanced`:

```bash
video_processing/enhance_video.sh "/path/to/tape.mpg" 0 \
    --profile balanced --settings-in-name --test
```

For a VHS tape captured as DV over S-Video, the same preview uses `vhsdv`
and covers the bottom eight rows:

```bash
video_processing/enhance_video.sh "/path/to/capture.dv" 8 \
    --profile vhsdv --settings-in-name --test
```

This keeps the source dimensions and makes an MP4 with AAC audio. It also
deinterlaces when needed: it turns the alternating odd/even lines recorded
at different moments into full pictures for modern displays.
The explicit `0` keeps the bottom edge of the picture. Analog tape transfers
can have a flickering band there, called **head-switching noise**. If yours
does, use an even mask size such as `8` to cover the bottom eight rows with
black instead. For a DV capture, use 8 for an analog tape and 0 for a native
Digital8 or MiniDV recording. The reviewed-DVD batch below defaults to an
eight-row mask; choose the mask by inspecting the transfer rather than
assuming every DVD needs one. `--settings-in-name` puts the profile and other settings in
the video filename, so the previews can be told apart; see
[filename examples](#keep-settings-in-the-filename).

Read and accept the summary of inputs, settings and outputs. The tool prints
its output path under `~/VideoPreservation/non-ai/<run-id>/videos/`; settings
and logs are kept in the same run. Each invocation creates a new run and
keeps the source.

Then make the same preview without cleanup by leaving out `--profile` and
its name: with no profile, no cleanup is applied. Compare the two previews
[side by side](../compare/README.md#compare-two-versions-side-by-side)
at the same moments, looking at faces, fine detail, motion and dark areas. If
noise remains, try the stronger `aggressive`. If detail looks smeared, try a
lighter profile (`dvd_hq` for a DVD, `dv` for a DV capture) or no profile at
all. When one looks right, rerun its command without `--test` to process the
whole video.

If verification fails, a completed encode is kept with an `.unverified`
suffix; follow the reported failed check before using it. See
[output locations](../docs/output-layout.md), and
[video terms](../docs/video-terms.md) for codec versus container, frame and
field rates, colour sampling, and the other terms used below.

## Which script to use

Find what you have; each table lists what you can do with it. Run any script
with `--help` for its full interface.

Choose [a tape captured as DV](#a-tape-captured-as-dv),
[camcorder clips](#camcorder-clips-one-video-per-day),
[DVD transfers](#dvd-transfers), or [a finished video](#any-finished-video).

### A tape captured as DV

A VHS, Video8 or Hi8 tape played into a DV device, or a Digital8 tape the
camcorder recorded itself, captured to a `.dv` file.

| To | Use |
|---|---|
| Make one copy to watch or share | `enhance_video.sh`; see the [examples](#make-a-copy-to-watch-or-share) for analog and native Digital8 recordings |
| Reduce noise in that copy | add `--profile hi8dv`, `vhsdv`, `vhsdv_composite` or `dv` ([which one](#choose-a-cleanup-profile)) |
| Make several copies with the same settings and embedded chapters | `batch_enhance_video.sh`; choose the source type and [output settings](#batch-enhancing-tape-captures) |
| Keep a compact archival copy of a VHS capture: interlaced, nothing enhanced | `convert_vhs_dv.sh` |

### Camcorder clips, one video per day

Sony AVCHD clips, or Digital8 recordings with the camcorder's date and time on
each clip, become one [daily video](#what-is-a-daily-video) per recording day.

| To | Use |
|---|---|
| Sort a flat AVCHD `STREAM` folder into one folder per day, as links | `sony_avchd_by_day.sh` |
| See each day's clips on one sheet of thumbnail pictures (a contact sheet), to name the day | `sony_day_contact_sheets.sh` |
| Make daily videos from an AVCHD folder | `create_daily_avchd_distribution.sh --input-root DIR`; `--day YYYYMMDD` selects one day |
| Make daily videos from Digital8 recordings | `create_daily_dv_distribution.sh --input-root DIR`; run with `--dry-run` to check recording times first |
| Make every day's video that does not exist yet | `build_daily_distributions.sh --input-root DIR` ([below](#building-every-day-in-one-pass)) |
| Check the daily videos against their clips | `check_daily_distribution.sh` |

For Digital8, `create_daily_dv_distribution.sh --input-root DIR` reads the
`TAPE_ID_YYYY.MM.DD_HH-MM-SS.dv` files written by `capture_tape.sh -t dv`,
including names with dots between clock fields or numeric segment suffixes.
It also accepts `dv.*.dv` and `dv.*.avi` files. No renaming is needed;
start with `--dry-run` to review recording days and time anomalies.
With a single `DAY_DIR`, captures play in the order of their filename
timestamps, regardless of tape ID; the batch sweep uses that same order.

### DVD transfers

| To | Use |
|---|---|
| Encode every trimmed, chaptered MPG (`*_trimmed.mpg`) in a folder | `batch_denoise_dvd_mpg.sh` ([below](#batch-enhancing-reviewed-dvd-captures)) |
| Encode one DVD MPG | [`dvd_transcode.sh`](../dvd_preservation/dvd_transcode.sh); see the [DVD workflow](../dvd_preservation/DVD_PRESERVATION_WORKFLOW.md#step-3--encode) |

### Any finished video

| To | Use |
|---|---|
| Make a copy most players accept: H.264 with 4:2:0 colour | `encode_distribution_copy.sh` |
| Change AC-3 sound a player will not play to AAC, keeping the picture | `convert_aac.sh` |
| Check or correct an MP4 or MKV's aspect ratio without re-encoding | `fix_sar.py` |
| Cut selected chapters from an MP4 into a new MP4 | `extract_chapter_range.sh` ([below](#extracting-a-chapter-range)) |
| Copy compatible MKV streams into MP4 without re-encoding | [`lossless_remux.sh`](../lossless_remux.sh) |
| Correct the sound offset of a deinterlaced copy | [`fix_enhanced_audio_sync.sh`](../fix_enhanced_audio_sync.sh) |

`convert_aac.sh` preserves the source channel layout: a 5.1 track stays 5.1.
Players that require stereo need a separate downmix (combining the surround
channels into left and right).

## Make a copy to watch or share

### Choose by the original tape, not the `.dv` extension

A `.dv` file can contain an analog Hi8/VHS transfer or a native Digital8
recording. Choose the row for what was **originally recorded on the tape**.
Using a Digital8 camcorder to play a Hi8 tape still makes it a Hi8 transfer.

For a viewing copy, start with a preview of up to 30 seconds using one of
these commands. Run it from the repository root and replace `"capture.dv"`
with your capture's path. Review the preview before removing `--test` for
the full capture.

| What was recorded | Command | Why this choice |
|---|---|---|
| Analog Hi8 or Video8, captured through a Digital8 camcorder | `video_processing/enhance_video.sh "capture.dv" 8 --settings-in-name --test` | Cover the bottom eight rows, where analog tape noise commonly appears. |
| Native Digital8 or MiniDV recording | `video_processing/enhance_video.sh "capture.dv" 0 --settings-in-name --test` | Keep the whole picture, including the bottom edge. |
| VHS, captured through a camcorder's analog-to-DV passthrough | `video_processing/enhance_video.sh "capture.dv" 8 --settings-in-name --test` | Cover the bottom eight rows, as for the other analog transfers. |

The Hi8 and VHS commands are intentionally the same: by default
`enhance_video.sh` makes a viewing copy without source-specific noise
reduction or sharpening. All three keep the capture's stored dimensions, turn
each interlaced field into a full picture (about 59.94 pictures per second for
NTSC DV, 50 for PAL), and encode an MP4 at CRF 20 with AAC sound. The number
`8` or `0` is the bottom mask in pixels; choose another even number if visual
review calls for it. To keep the DV's sound uncompressed instead, add
`--audio pcm`; the copy is then an MKV.

The command prints its output path under
`~/VideoPreservation/non-ai/<run-id>/videos/`; keep the original DV and its
capture log. See [output locations](../docs/output-layout.md).

### Keep settings in the filename

The examples include `--settings-in-name` so the video filename carries the
cleanup profile, if one is applied, then the frame rate, CRF, bottom mask and
processing timestamp. An upscale factor is included when greater than 1.
For example, after removing `--test`, the analog viewing-copy commands produce:

```text
capture_60fps_crf20_mask8_<timestamp>.mp4
```

With `--profile hi8dv --crf 23`, the name becomes:

```text
capture_hi8dv_60fps_crf23_mask8_<timestamp>.mp4
```

`capture` stands for your input filename without `.dv`; `<timestamp>` is the
processing date and time, such as `20261128_112037`. Test clips use `TEST`
instead of the timestamp. The frame-rate label is included for deinterlaced
inputs; progressive inputs omit it.

At the default output location, omitting this option uses just `capture.mp4`
(or `capture_TEST.mp4` for a preview), with settings recorded in `run.json` and
`run.md` beside the `videos/` folder. Keep those records for the complete
settings, including audio and encoder preset, even when using descriptive
filenames. `--settings-in-name` also works with `batch_enhance_video.sh`.

### Choose quality and file size with `--crf`

CRF (Constant Rate Factor) is the compression-quality setting: lower numbers
generally retain more detail and make larger files; higher numbers make
smaller files with more loss. The commands above default to CRF 20; CRF 23
usually saves space. Use `--crf N` to choose a value from 0 to 51. For
example, to preview an analog Hi8 or VHS viewing copy at CRF 23:

```bash
video_processing/enhance_video.sh "capture.dv" 8 \
    --crf 23 --settings-in-name --test
```

For native Digital8, change the bottom mask from `8` to `0`. Remove `--test`
to process the full tape. `--crf` also works with the cleanup profiles below.

### If you also want noise reduction and sharpening

Add a cleanup profile to the command chosen above:

| Original source and connection | Add | What it selects |
|---|---|---|
| Hi8 through a Digital8 camcorder | `--profile hi8dv` | Cleanup settings for analog Hi8 captured as DV. |
| Native Digital8 or MiniDV | `--profile dv` | Cleanup settings for a digital DV recording. |
| VHS through a camcorder's S-Video passthrough | `--profile vhsdv` | Cleanup settings for VHS captured as DV through S-Video. |
| VHS through a camcorder's composite passthrough | `--profile vhsdv_composite` | VHS cleanup with additional colour-noise reduction for the composite connection. |

For example, preview cleanup of a Hi8 capture at CRF 23 while keeping the
viewing-copy size, frame rate and audio settings:

```bash
video_processing/enhance_video.sh "capture.dv" 8 \
    --profile hi8dv --crf 23 --settings-in-name --test
```

Compare the preview with the source before processing the full tape. These
profiles use conventional FFmpeg filters, not AI enhancement.

### If the copy needs chapters or you have several captures

Use [batch-enhancing tape captures](#batch-enhancing-tape-captures), even for
one capture when its chapters should be embedded during processing. Choose
`--source-type hi8`, `--source-type digital8` or `--source-type vhs` using the
same original-tape distinction above. That command requires a chapter list
beside each capture, or `--no-chapters` if you do not want chapters. The
single-file commands above do not automatically embed a chapter list.

For a whole collection,
[`examples/enhance_tape_distribution.sh`](../examples/README.md#enhance_tape_distributionsh)
runs the batch tool for you: it reads each capture's source type and mask
from its filename and skips captures whose finished copy already exists. It
follows one collection's naming, so copy it and adapt it to yours.

## What is a daily video?

A **daily video** combines the camcorder clips recorded on one calendar day
into a single MP4 to watch or share. The clips play in recording order, and
each original clip becomes a chapter, initially named from its recording
date and time. The day refers to when the footage was recorded.

For example, the clips from `20080614` become one video with chapters that
let you jump to each clip. Use `create_daily_avchd_distribution.sh` for AVCHD
clips or `create_daily_dv_distribution.sh` for Digital8 recordings.
[Building every day in one pass](#building-every-day-in-one-pass) explains how
to process a whole collection.

## Batch-enhancing reviewed DVD captures

Every MPG needs its chapters beside it, in `<stem>.annotations/chapters.txt`:
marked on the MPG itself (`chapters/chapters.sh viewer-edit --new`), or
seeded from a DV capture of the same tape and then placed, audited and
reviewed until its `chapter_seed_record.json` says `REVIEWED` (see
[chapters](../chapters/README.md#start-here)). Inspect the plan for the complete
directory first:

```bash
./video_processing/batch_denoise_dvd_mpg.sh --dry-run \
    --output-dir /path/to/denoised-mp4 \
    /path/to/DVDs
```

Check the inputs, chapter files and output settings, then start encoding:

```bash
./video_processing/batch_denoise_dvd_mpg.sh --yes \
    --output-dir /path/to/denoised-mp4 \
    /path/to/DVDs
```

The batch tool checks every `*_trimmed.mpg` before encoding any of them.
It uses `balanced` below 7 Mb/s and `dvd_hq` at or above 7 Mb/s. It reads the
container average bitrate and falls back to file size divided by duration when
needed, rather than trusting the filename. A keyframe is a picture a player can
start decoding without earlier pictures. The tool forces one at every reviewed
chapter and embeds those chapters in the resulting MP4. The other settings
default as below, and each option applies to every file in the batch:

| Setting | Default | Option |
|---|---|---|
| Profile | `balanced`, or `dvd_hq` at 7 Mb/s or more | `--profile balanced\|dvd_hq\|aggressive\|halo\|dv\|none` |
| Scale | 1 (native) | `--scale 2` |
| Frame rate | field rate (about 59.94 frames per second) | `--frame-rate 30` |
| Quality | CRF 23 | `--crf N` |
| Bottom mask | the profile's: 8 px, or 0 with `dv` and `none` | `--mask N` |
| Sound | AAC | — |

The sound is always AAC: a DVD's AC-3 or MP2 sound cannot be kept as PCM.

Completion records are stored under `RUN_DIR/state/dvd_mpg_batch_records` (one
`<stem>.json` per source), so rerunning the same command skips current outputs
and continues after an interruption. A run keeps the settings it was started
with: a rerun with a different `--crf`, for example, starts a new run and
encodes every file again, and `--run-dir` naming a run started with other
settings is refused. Use `--only NAME` (a stem, file name or glob, repeatable)
to encode one or a few sources without touching the rest, and `--force` only
when an existing output really should be recreated.

Every non-dry run keeps each source's complete encoder output as
`RUN_DIR/logs/<stem>.log` and the whole batch in `RUN_DIR/run.log`; start from
the source's own log when diagnosing a failure. For unattended work,
`--continue-on-failure` records per-file encoding and verification failures
and continues with later inputs. A completed video that failed verification is
retained as `.unverified`; an encoding failure records the source, exit
status, and batch log without treating a partial file as usable output. The
command still returns failure after finishing the queue.

On the next run, a matching `verification_failed` record resumes verification
of its saved `.unverified` file. If it passes, the batch restores the `.mp4`
name, applies chapters, and marks it complete without encoding it again.

The audio of the chaptered MP4 is checked once more, as `enhance_video.sh`
checks every encode: it starts with the first picture, its container discards
the AAC encoder delay, and it ends where the source's does, each to one output
picture, the end allowing a further 1 ms because containers place it to the
millisecond (`lib/av_sync_check.py`). A file that fails it is kept as
`.unverified` and handled like any other verification failure: deferred and
resumed under `--continue-on-failure`, the batch stopped without it.

### Sound from raw DV

Each DV frame holds its own picture's sound, usually in slightly more or fewer
samples than 48,000 a second needs. FFmpeg times that sound by counting
samples, which leaves it up to a whole DV frame from its picture.
`enhance_video.sh` and `create_daily_dv_distribution.sh` time it from the
frames instead (`lib/dv_sound_timing.py`): every sample is kept, none is added
or resampled, and clips recorded with different audio clocks each keep their
own timing. The finished file is then checked at every picture, to one output
picture. The check works from sample counts and timestamps; to compare the
sound and pictures themselves, use `dv/measure_av_sync.py`.

This applies to raw `.dv` files, and to the DV frames a daily distribution
joins. `enhance_video.sh` leaves DV in an AVI or MKV with its audio stream's
own timestamps, whose offset may be intended. A DV with a frame that carries
no sound also keeps FFmpeg's timestamps. Both cases are reported.

## Batch-enhancing tape captures

`batch_enhance_video.sh` needs only the source type, because the file cannot
show whether its tape was analog:

```text
--source-type vhs|hi8|digital8   required
--scale 1|2                      default 1
--frame-rate 60|30               default 60
--crf 0..51                      default 20
--audio aac|pcm                  default aac
```

Here `--scale 1` keeps the stored dimensions and `--scale 2` doubles both width
and height. `--frame-rate 60` makes about 59.94 full pictures per second from
NTSC DV, retaining each field's moment of motion; `30` makes about 29.97.
`--audio aac` compresses sound in MP4 to save space; `pcm` keeps uncompressed
sound in MKV. CRF controls video quality and size as explained above.

The source type selects the cleanup profile and its default bottom mask:
`vhsdv` and `hi8dv` default to 8px, while native Digital8 uses the `dv`
profile with 0px. Use `--mask N` to override it. The encoder preset remains
`slower`; output directory, thread count, and interactive confirmation retain
their operational defaults.

Chapters work as they do in `batch_denoise_dvd_mpg.sh`, through the same code
(`lib/encoded_chapters.sh`). Every source needs
`<stem>.annotations/chapters.txt` beside it, and every list is checked before
the first encode, so a missing one stops the batch at once and names it. Each
mark is forced as an H.264 keyframe, and the marks are embedded in the output.
An MP4 is remuxed to take them, so its audio is checked again against the
source.

For a standalone `chapters.txt` beside a DV in a read-only archive, use the
[temporary staging workaround](../chapters/README.md#stage-an-existing-chapter-list-for-encoding)
to preserve chapter keyframes without writing into the archive. It leaves a
DV link and converted chapter list in `tmp`; remove that staging folder after
successful processing and review, as shown in the example.

If only the chapter step fails, the same command adds the chapters without
encoding again. An encode that fails a check is kept as `.unverified`, and the
same command checks it again with `--verify-existing` instead of encoding it;
delete the file to encode that source again. A run continues only with the
lists it started with: edit a list after a run with `chapters/chapters.sh
apply` instead. `--no-chapters` encodes without chapters, and the run says so.

The batch keeps per-source recovery records in `state/*.recovery.json`,
independently of its log. They retain the exact output and final destination,
including dated `.unverified` names, and the chapter list and timing metadata.
Recovery therefore works after `tee` stops even when the log footer is
missing. A verified file whose publication or manifest update failed resumes
that step; a changed file is checked again. If a verified record lacks chapter
metadata, verification rebuilds that metadata without encoding again.

After each source completes, its source/output association is saved in
`run.json` and `run.md`. The temporary `.encoded`, `.output` and
`.recovery.json` state files for that source are removed, followed by `state/`
when empty. Completed sources are skipped using the manifest on a retry;
failed sources retain their recovery records. Resuming an older run also
migrates and removes its completed state markers. Videos, logs and chapter
artifacts remain as the permanent record.

A retained-output log entry can also supply the recovery path. Removing the
retained file permits a new encode, with the missing path reported first.
Unavailable output storage prevents encoding and preserves the records. Keep
recovery records with their run.

An unchecked output is retained under an `.unverified` name even if its recovery
record cannot be written. Record-write failures are reported per tape, and the
batch continues with its remaining tapes and prints its summary.

Copies are named as [single-file copies are](#keep-settings-in-the-filename):
with `--settings-in-name`, `<stem>_hi8dv_60fps_crf23_mask8_<timestamp>.mp4`.
Use that option for copies you will move out of the run, away from their
`run.json`.

Profiles use gentler noise reduction across neighbouring pictures at field
rate because those pictures are closer together in time. `enhance_video.sh`
and `dvd_transcode.sh` select the profile variant from the output frame rate
after deinterlacing: FFmpeg's `bwdif` deinterlacing filter in mode 0 uses the
30fps variant, while bwdif mode 1 uses the 60fps variant. Progressive inputs
above 45fps also use the 60fps variant. In `dvd_transcode.sh`, retaining
interlacing is available only with `--profile none`; named filtering profiles
are progressive and reject `--interlaced`.

Native-resolution Hi8 with PCM audio in MKV:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type hi8 --scale 1 --frame-rate 30 --crf 20 --audio pcm \
    --settings-in-name \
    family_tape.dv
```

To compare temporal resolution, change only the frame rate:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type hi8 --scale 1 --frame-rate 60 --crf 20 --audio pcm \
    --settings-in-name \
    family_tape.dv
```

Native-resolution VHS output using AAC/MP4:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type vhs --scale 1 --frame-rate 30 --crf 23 --audio aac \
    --settings-in-name \
    tape.dv
```

Two-times, field-rate Digital8 output in an explicit directory:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type digital8 --scale 2 --frame-rate 60 --crf 16 --audio pcm \
    --settings-in-name --output-dir /archive/distribution tape.dv
```

## Ingesting an AVCHD camcorder

AVCHD (Advanced Video Coding High Definition) is a camcorder recording format,
usually stored as `.MTS` clips. A direct copy of a camcorder hard drive keeps
the AVCHD structure intact, with clips numbered in recording order under
`AVCHD/BDMV/STREAM`:

```text
AVCHD/BDMV/STREAM/00000.MTS
AVCHD/BDMV/STREAM/00001.MTS
...
```

Each clip carries its recording time inside the AVCHD stream, readable with
`exiftool -DateTimeOriginal`. Start directly from your saved `STREAM` folder;
no renamed clips or by-day links are required:

```bash
avchd_stream="/path/to/AVCHD/BDMV/STREAM"
video_processing/create_daily_avchd_distribution.sh \
    --input-root "$avchd_stream" --dry-run
```

Inspect the reported recording dates, clip order and anomalies. This dry run
writes a grouping report under `/tmp/avchd-day-plan-recording-time-metadata/`
(or under `TMPDIR` when set); it does not encode videos. Once the plan is
right, encode the daily videos:

```bash
video_processing/create_daily_avchd_distribution.sh \
    --input-root "$avchd_stream" --run-id avchd-first
```

Read the preflight summary and confirm. One chaptered MP4 per recording day
goes in `~/VideoPreservation/non-ai/avchd-first/videos/`, with logs and settings
in the run. `VIDEO_PRESERVATION_ROOT` changes that root. Add `--day YYYYMMDD`
to process just one date from the plan; choose a new run ID for a new job.
The source clips stay unchanged. Inspect the reported outputs with `ffprobe`
and watch them with `mpv`, checking the chapter transitions and sound.

### Optional by-day links and a separate audit

A by-day view is useful for browsing, contact sheets, resumable batch sweeps
and the separate `check_daily_distribution.sh` auditor. Build it from the
same saved clips, with both paths explicit:

```bash
avchd_by_day="$HOME/sony-by-day"
video_processing/sony_avchd_by_day.sh \
    --source "$avchd_stream" --target "$avchd_by_day" --dry-run
video_processing/sony_avchd_by_day.sh \
    --source "$avchd_stream" --target "$avchd_by_day"
```

This creates relative symbolic links, keeping the original AVCHD directory
unchanged. The links are named `sony.YYYYMMDD-HHMMSS.NNNNN.MTS`, where the
timestamp comes from the clip and `NNNNN` is its original camera number.
Keep this naming when using the positional `DAY_DIR` interface or auditor;
the recursive `--input-root` producer can read original `00000.MTS` names.

Audit the run made above against this view:

```bash
avchd_run="${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/non-ai/avchd-first"
video_processing/check_daily_distribution.sh \
    --input-root "$avchd_by_day" --run-dir "$avchd_run"
```

The auditor requires per-day directories and timestamped link names; it does
not accept a flat `STREAM` folder as its source view. If you encoded only one
day, add the same `--day YYYYMMDD` to the audit. To save the completed run to
an existing archive directory:

```bash
rsync -a --exclude work/ "$avchd_run" "/path/to/archive/"
```

Save the original AVCHD tree separately as well. By-day links are a view of
those files, not a backup of them.

## Building every day in one pass

The `create_daily_*_distribution.sh` scripts accept one `DAY_DIR`, or discover
recording days recursively with `--input-root`. For a tree already organized
into day directories, `build_daily_distributions.sh` adds a resumable sweep
that skips days with finished outputs. Give the source root explicitly and
inspect the plan:

```bash
./video_processing/build_daily_distributions.sh \
    --input-root "$HOME/sony-by-day"
```

Encode one pending day, then inspect its video and audit result before
starting the collection:

```bash
./video_processing/build_daily_distributions.sh \
    --input-root "$HOME/sony-by-day" --run-id avchd-batch --yes --limit 1
./video_processing/check_daily_distribution.sh \
    --input-root "$HOME/sony-by-day" \
    --run-dir "${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/non-ai/avchd-batch"
```

The audit will also list the days still pending. After checking the completed
day, continue in the same run; it skips that output:

```bash
./video_processing/build_daily_distributions.sh \
    --input-root "$HOME/sony-by-day" --run-id avchd-batch --yes
./video_processing/check_daily_distribution.sh \
    --input-root "$HOME/sony-by-day" \
    --run-dir "${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/non-ai/avchd-batch"
```

The sweep and `check_daily_distribution.sh` read whether a tree holds AVCHD
clips or DV captures from the files in its day directories, and use the same
rules, so the producer, the sweep, and the audit agree on which days exist and
which are finished. Give `--kind avchd` or `--kind dv` only for a tree that
holds both kinds, or neither yet.

The plan reports the encoding settings the sweep would use — CRF, preset,
deinterlace mode and the resulting frame rate, audio, and the output path — by
running the producer's own `--dry-run` against the first pending day and
showing the resolved values. Use `--no-probe` when only the day list is wanted.

Nothing is encoded without `--yes`; the default run prints the plan. A day
counts as done when the output root holds a non-`unverified`
`.mp4` starting with its `YYYYMMDD`, so the sweep is resumable, and an output
renamed descriptively after the fact — `20111223-Visiting_Grandparents.mp4` — is still
recognised. Days whose sources are missing, whose directory name does not parse
as a day, or whose last encode failed verification are reported and skipped
rather than passed over silently.

By default the sweep stops at the first failed day; `--keep-going` continues.

Because a sweep can run unattended for hours, it provides:

- **A recorded settings signature.** The skip rule reads only whether an output
  exists, never what produced it. Resuming a tree at a different CRF would
  otherwise leave half of it at one setting and half at another — invisibly, in
  the AVCHD case, whose output is a bare `YYYYMMDD.mp4` with no settings in the
  name. A run whose settings differ from the recorded ones is refused; a plan
  run only warns. `--threads` is excluded, being a machine-local resource knob
  rather than an output setting.
- **A stop that lands on a day boundary.** Creating a `STOP` file in the run
  directory ends the sweep after the current day finishes, rather than abandoning a
  part-finished encode. The exact `touch` command is printed at the start of
  every run and in the plan, so it does not have to be looked up mid-sweep.
  Ctrl+C does the same but also reaches the running encode, so that day is
  redone next run; the STOP file is the better choice under tmux or screen.
  A stopped sweep exits 3, and a plain re-run resumes.
- **A batch log** (`<LOG_ROOT>/sweep.log`) alongside the per-day logs, recording
  the plan, skipped days, processing order, and summary.
- **Elapsed time and an ETA per day**, averaged from the days completed in the
  run so far, so it is possible to tell whether a sweep will finish overnight.

Producer options are passed straight through (`--crf`, `--preset`,
`--audio-bitrate`, `--mode0`, `--threads`, plus `--surround` for AVCHD and
`--mask` for DV). A kind-specific option given for a tree of the other kind
is an error, not a silent no-op. Both producers default to half the machine's
logical CPUs, minimum 4; `--threads` is excluded from the settings signature,
so varying it between runs of one sweep is not a settings change.

Although the naming prefix and the defaults say `sony`, nothing in the
transform is vendor-specific: any camera writing AVCHD `.MTS` clips with
`DateTimeOriginal` will group correctly.

## Extracting a chapter range

`extract_chapter_range.sh` creates a standalone file from a range selected by
chapter number or title.

`extract_chapter_range.sh` produces a video;
[`../chapters/extract_chapters_from_videos.sh`](../chapters/extract_chapters_from_videos.sh)
only reports the chapters found in a collection.

List the chapters, inspect how far the start must move to a decodable
keyframe (the **keyframe snap**), and then extract:

```bash
# 1. See what the tape holds.
./video_processing/extract_chapter_range.sh --list tape.mp4

# 2. Plan the cut and refuse a bad one, rather than being warned after the fact.
./video_processing/extract_chapter_range.sh \
    --from 'Opening Song' --to Finale --dry-run --max-snap 0.5 tape.mp4

# 3. Extract only once the reported snap is acceptable.
./video_processing/extract_chapter_range.sh \
    --from 'Opening Song' --to Finale --max-snap 0.5 -o for-grandma.mp4 tape.mp4
```

Check the first and last few seconds before distributing the result. Video
boundaries are frame-based, while AAC packet boundaries are approximate.

Only MP4 is read and written. In Matroska and MPEG streams with B-frames,
ffmpeg's stream-copy seek can start a whole GOP early, so other containers are
refused (detected from the file, not its name); remux one first with `ffmpeg
-i IN -map 0:v -map '0:a?' -c copy OUT.mp4`, then run `fix_sar.py
--source=IN OUT.mp4`: a stream copy keeps an MKV's pixel aspect only in the MP4
container tag, which Firefox ignores, or loses it entirely. `--output` must end
in `.mp4`.

Before anything is written the extract is checked by content: its leading
video packets (up to 2000) must occur in the source exactly once within 300 s
of the chosen keyframe, starting at that keyframe, and its length must match
the plan within 0.25 s. A match elsewhere is refused with the place the copy
really began; matches at several places (repeated identical material) are
refused because the start cannot be established.

The record keeps the verified start, the number of packets compared, the
planned length and, for `--range`, each range's evidence and the length the
joined file was checked against.

`--snap-warn` reports a large keyframe adjustment and continues; `--max-snap`
refuses an extraction that exceeds the limit.

`--from` and `--to` take a chapter number or any text matching one title. Text
matching one title exactly wins over a partial match; text matching several
chapters is refused with the candidates listed, so a wrong guess never silently
picks the wrong scene. Both are optional: omitting `--from` starts at the first
chapter and omitting `--to` runs to the end of the tape.

To omit material between wanted sections, repeat `--range FROM TO`. Each pair
is inclusive and accepts the same chapter numbers or title matching as
`--from` and `--to`. Ranges must be chronological and cannot overlap. Each
range is independently snapped and stream-copied, then the parts are joined
without re-encoding and all retained chapters are rebased onto the combined
timeline:

```bash
./video_processing/extract_chapter_range.sh \
    --range 4 4 \
    --range 6 7 \
    -o family-visit.mp4 \
    tape.mp4
```

The retained chapters are rebased so the first starts at zero. Video and audio
are stream-copied without re-encoding.

### Keyframe snapping

A GOP (Group of Pictures) is a sequence of compressed pictures whose decoding
depends on a keyframe. Its length determines how far a cut may need to move
when copying video without re-encoding.

A stream copy can only start on a keyframe. The script measures and reports the
distance from the requested chapter mark to the selected keyframe. Marks at
scene changes often have a nearby keyframe; marks inside a continuous take may
move by as much as a GOP.

The daily distribution encoders request keyframes at chapter marks, but the
extractor still measures the actual keyframes present in the input file.

The default `--snap forward` excludes whole frames from the preceding chapter
but may remove the beginning of the requested chapter. A half-frame tolerance
prevents timestamp rounding from causing an unnecessary whole-GOP jump.

`--snap back` makes the opposite trade: all of the wanted chapter, preceded by
up to a GOP of the one before it.

The selected distance is always printed. `--snap-warn` flags a large move and
`--max-snap` refuses it. When forward snapping removes too much wanted footage,
use `--snap back` or include the preceding chapter. Backward snapping can add
up to one GOP from the preceding chapter.

### What the boundaries actually guarantee

**Video, start.** Forward snapping begins at the first keyframe no earlier than
half a video frame before the mark. A keyframe inside that tolerance is the
keyframe of the frame the mark falls within and is treated as being at the
mark; anything earlier is passed over for the next one. So no **whole** frame
of the preceding chapter is carried in, and at most part of the frame
containing the mark precedes it.

Validation compares the first output picture with the source pictures around
the selected keyframe.

**Video, end.** Packet-accurate rather than frame-exact: ffmpeg stops copying
when decode timestamps reach the end of the last chapter, so B-frame reordering
can drop the final frame or two. Those frames border the chapter deliberately
excluded.

**Audio, both ends — weaker than the video guarantee.** AAC packets are
independently timestamped and do not align with video keyframes. An audio
packet beginning slightly before the selected keyframe can be carried in, and
the last packet can straddle the next chapter's start. Measured on a synthetic
case, audio began about 10 ms before the first video frame.

Video can exclude every whole frame from the preceding chapter, but audio may
include part of a boundary packet. Exact audiovisual boundaries require
re-encoding at least the packets at each end. Check by ear when the boundary
must exclude unrelated or private audio.

Every extract writes `<output-stem>.annotations/extract_record.json` beside the
output, recording the source, the chapter range, and the requested and actual
start, including the keyframe snap distance.

## Examples from the repository root

These commands serve different purposes; they are not steps to run in order.
For Hi8, Digital8 or VHS captured as DV, start with the
[source-by-source commands above](#make-a-copy-to-watch-or-share).

| Goal | Example | Result |
|---|---|---|
| Make a viewing copy of a tape capture | Use the [Hi8, Digital8 or VHS row](#make-a-copy-to-watch-or-share) | An MP4 with the appropriate bottom mask; optional source-specific cleanup. |
| Make a compact archival copy of VHS captured as DV | `./video_processing/convert_vhs_dv.sh "tape.dv"` | A conversion retaining interlacing, with no picture enhancement. Keep the original DV. |
| Make an existing video easier to play or share | `./video_processing/encode_distribution_copy.sh "archival_master.mkv"` | A separate H.264/MP4 copy; see [audio choices and output naming](#start-with-an-existing-video). |
| Correct a copy whose displayed shape differs from its source | `./video_processing/fix_sar.py "output.mkv" --source "archival_master.mkv"` | An aspect-ratio metadata correction in `output.mkv`, using the source as the reference. No picture re-encode. |

## Run directories

New default output lives under `$VIDEO_PRESERVATION_ROOT/non-ai/<run-id>`.
The distribution and enhancement batches accept `--run-dir` and `--run-id`;
without either, matching unfinished batches resume automatically. Children
append source/output records to the batch manifest rather than replacing it.
DVD batch ledgers are in `state/dvd_mpg_batch_records`, with logs in `logs/`
and `run.log`. Use the same `--run-dir` to explicitly revisit a completed batch.

Explicit output destinations remain supported, but files outside the run must
be backed up separately. See [where the tools put their output](../docs/output-layout.md).
