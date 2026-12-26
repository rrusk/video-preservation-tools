# Video Preservation Tools

Tools for preserving home videos: capturing Hi8, Digital8 and VHS tapes,
saving the contents of DVDs, checking captures for dropouts and lost frames,
marking chapters, comparing copies side by side, and making copies to watch
and share.

They run from the command line on Linux and are built on FFmpeg, mpv and
Python. They grew out of preserving one collection of family tapes and DVDs,
and are tested on Ubuntu 26.04. Scripts specific to that collection are kept in
[`examples/`](examples/README.md), to copy and adapt.

This repository contains non-AI video-processing tools. AI upscaling is a
separate project, but the tools here work on AI-enhanced copies like any other
video.

## Getting started

On the repository's GitHub page, open the green **Code** button and copy its
clone address. Replace `PASTE_CLONE_ADDRESS_HERE` below with that address,
then install Git, download the tools, and enter the repository:

```bash
sudo apt update
sudo apt install git
git clone "PASTE_CLONE_ADDRESS_HERE" video-preservation-tools
cd video-preservation-tools
```

If you already have a checkout, enter that directory instead. Run the example
commands from this repository root. Replace quoted `/path/to/...` examples
with your own paths; keep the quotes when a filename contains spaces.

The tools are built on FFmpeg, mpv and Python 3. On Ubuntu 26.04, this
installs what most of them use beyond a standard desktop install:

```bash
sudo apt install ffmpeg mpv bc gawk mkvtoolnix mediainfo libimage-exiftool-perl \
    socat imagemagick xxhash python3-numpy python3-opencv python3-pil python3-tk \
    build-essential pkg-config git zlib1g-dev
./install_gpac.sh
```

Ubuntu 26.04 has no gpac package, so [install_gpac.sh](install_gpac.sh) builds
the MP4Box the chapter and aspect tools use from GPAC's source, the release
the tests use, and installs it in `/opt`. The last four apt packages are
what that build needs.

A few areas need more:

| For | Also install |
|---|---|
| Capturing through a Digital8 camcorder | `dvgrab` |
| Capturing through a Hauppauge capture device | `v4l-utils alsa-utils` |
| Saving and checking DVDs | `lsdvd dvdbackup udftools ogmtools mplayer` |
| Reading chapter names off DVD menu pictures | `tesseract-ocr` |
| Making a DVD | `dvdauthor genisoimage growisofs` |
| The VLC side-by-side viewer | `vlc` |

Run a tool with `--help` to see how to use it.
[`tests/ci-apt-packages.txt`](tests/ci-apt-packages.txt) lists what the test
suite itself uses.

## Where to start

You can use existing videos directly, wherever they are stored. There is no
import step and no need to capture a tape before using the other tools.

| What you have or want | First steps |
|---|---|
| A tape to capture | [Choose the capture connection and record it](capture/Video_Capture.md#start-a-capture), then check the result |
| An existing video to make easier to play or share | [Inspect it and make an MP4 copy](video_processing/README.md#start-with-an-existing-video) |
| An existing video to clean up or deinterlace | [Preview an enhancement](video_processing/README.md#enhance-an-existing-video) before processing the whole file |
| An MP4 or MKV to add chapters to | [Mark chapters while watching](chapters/README.md#add-chapters-to-a-video), or apply a typed list |
| Camcorder clips to combine by recording day | [Start directly from an AVCHD folder](video_processing/README.md#ingesting-an-avchd-camcorder) |
| A DVD or ISO to preserve | [Extract its video](dvd_preservation/README.md#save-a-dvd) |
| A capture to check for lost frames or signal problems | [DV checks](dv/README.md) and [capture quality checks](capture/QualityChecks/README.md) |
| Glitches or damaged frames to review and repair | [Mark glitches while watching](dv/dv_annotate.sh), then use the [dropout tools](capture/QualityChecks/Dropouts/README.md) and [DV repair steps](dv/REPAIR.md) |
| A playable DVD to make from a VHS tape's capture | [DVD authoring](dvd_authoring/README.md) |
| Two versions of a video to compare | [Comparison tools](compare/README.md) |

Encoders make a separate copy; keep your original. Chapter and aspect-ratio
editors can change the video you give them. The
[output guide](docs/output-layout.md) explains where results go and which
tools edit or rename existing files.

Other folders hold keyboard controls and shared notes ([`docs/`](docs/)),
encode-quality experiments ([`quality_tests/`](quality_tests/README.md)) and the test suite
([`tests/`](tests/README.md)).

A few small tools sit at the top of the repository:

| Tool | What it does |
|---|---|
| `probe_video.py` | Inspect a video: interlacing, quality measures and other properties |
| `audit_capture.sh` | Check a capture folder is complete |
| `find_offset.sh` | Find the time offset between two recordings |
| `fix_enhanced_audio_sync.sh` | Correct the audio offset of a deinterlaced copy ([how it decides](docs/fix_enhanced_audio_sync.md)) |
| `lossless_remux.sh` | Change MKV to MP4 without re-encoding, keeping the pixel aspect |
| `probe_x264_settings.sh` | Show the x264 settings an encode used |

## Terms used in the guides

The guides explain common terms where you first need them. The
[video glossary](docs/video-terms.md) also covers formats, brightness and colour,
playback timing, compression settings, and quality-report abbreviations.

| Term | Meaning here |
|---|---|
| Capture | A digital recording of a tape playback. Capturing the tape again creates another capture; copying an existing file does not. |
| Distribution copy | A video encoded for convenient watching or sharing. Keep the original capture separately. |
| Sidecar / annotations | Companion files beside a video, holding chapter marks, glitch notes or alignment data, often in `<stem>.annotations/`. |
| Processing run | One processing job, with a folder containing its results, settings, logs and resume state. See [output layout](docs/output-layout.md). |
| Alignment | The timing relationship between two videos: which moments show the same footage. It can change along a tape. |
| Donor | Another capture used to supply clean frames where the capture being repaired is damaged. |
| SDR / HDR | Standard / high dynamic range: how brightness is represented, not the resolution. VHS, DV and DVD video are SDR. |
| Encode / re-encode | Compress picture or sound into a new representation. A lossy encode can discard detail; keep the source. |
| Remux / stream copy | Copy already-encoded picture and sound into a container without encoding them again. Chapters and file size can change while the encoded picture and sound stay the same. |
| CRF | Constant Rate Factor, a video compression-quality setting. Lower numbers generally retain more detail and make larger files. |

## One capture or two

Most of these tools need only the capture itself. A few were written for a
collection where many tapes also have an older DVD transfer, or were captured
twice. These need a second transfer of the same tape, which most collections
will not have:

| Tool | Needs |
|---|---|
| [`chapters/seed_mpg_chapters.sh`](chapters/seed_mpg_chapters.sh) | A DVD transfer (MPG) of the tape, to copy the DV's chapters onto |
| [`compare/compare_dv_captures.py`](compare/compare_dv_captures.py), [`capture/QualityChecks/Dropouts/compare_capture_units.py`](capture/QualityChecks/Dropouts/compare_capture_units.py) | Two captures of the tape |
| [`dv/dv_replace_frames.sh`](dv/dv_replace_frames.sh) | A clean recapture to take replacement frames from |

Others use a second transfer when there is one and work without it:

- [`dv/dv_annotate.sh`](dv/dv_annotate.sh) plays one DV alone while you mark
  glitches and chapters; given a second video of the tape, it plays the two
  side by side.
- [`capture/QualityChecks/hi8_quality.sh`](capture/QualityChecks/hi8_quality.sh)
  reports on one capture; given two, it adds the paired analysis.
- The [dropout findings](capture/QualityChecks/Dropouts/README.md) judge each
  event against the tape's DVD transfer or its other captures where there are
  any, and from the capture alone otherwise. Damaged frames can be mended from
  their neighbours without a second capture ([DV repair steps](dv/REPAIR.md)).

The comparison tools -- [`compare/dual_compare.sh`](compare/dual_compare.sh),
[`compare/blink_compare.sh`](compare/blink_compare.sh),
[`compare/blink_survey.sh`](compare/blink_survey.sh) and
[`compare/render_video_comparison.sh`](compare/render_video_comparison.sh) --
take any two versions of the same video, including an original and its
enhanced copy.

## Development

[`tests/README.md`](tests/README.md) explains how to set up and run the tests
and checks. GitHub runs them on every push.

## License

BSD 3-Clause; see [LICENSE](LICENSE).
