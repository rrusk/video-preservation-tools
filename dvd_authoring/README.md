# VHS-to-DVD Workflow

These scripts turn a capture of a VHS tape into an NTSC DVD-Video ISO,
optionally replace the chapter positions without another video encode, burn the
ISO to a disc, and verify that the recorded disc matches the ISO exactly. The
capture can be analog, or DV made by playing the tape through a DV camcorder or
converter.

**Authoring** builds the files and chapter structure a DVD player needs;
an **ISO image** packages that disc structure into one file for burning.
NTSC here means the 720×480, roughly 29.97-frame-per-second DVD standard.
See [video terms](../docs/video-terms.md) for interlacing, field order, audio
formats and compression settings.

Run the examples below from this directory, or use the full path to each
script from elsewhere in the repository.

## Tools

| Script | Purpose |
|---|---|
| `encode_dvd_iso.sh` | Encode a VHS capture as DVD-compliant MPEG-2 with a fixed VHS filter, create chapters, author a DVD-Video structure, and produce an ISO. |
| `reauthor_dvd_iso.sh` | Replace chapter positions in an existing DVD ISO without re-encoding its video or audio. |
| `burn_dvd.sh` | Burn an ISO to the first detected DVD drive at 4x speed. |
| `verify_dvd.sh` | Read the recorded DVD and compare its MD5 checksum with the source ISO. |

## Important assumptions

- `encode_dvd_iso.sh` is meant for VHS. Its picture filter is fixed and tuned
  for VHS, and it masks the bottom 8 lines for VHS head-switching noise by
  default; a Hi8 or Digital8 recording, or a DVD, would be filtered as if it
  were VHS. The other three tools do not touch the picture.
- The authoring scripts produce **NTSC DVD-Video** at 720x480 and 30000/1001
  frames per second. They are not a PAL workflow.
- Bitrate calculation targets a single-layer DVD-5 with a nominal capacity of
  4,700,000,000 bytes.
- NTSC DV input is treated as bottom-field-first. Other inputs use their
  reported field order, with an `idet` sample as a fallback.
- The encoder uses MPEG-2 video and 192 kb/s, 48 kHz, two-channel AC-3 audio.
- DVD chapter positions are retained, but DVD-Video IFO files do not carry the
  chapter titles supplied in a chapter file. The scripts print those titles so
  they can also be applied to an MKV archive if desired.
- Keep the original capture and archival video. A DVD-Video ISO is a viewing
  copy, not a replacement for the source.

## 1. Prepare chapter positions

There are two approaches.

### Explicit chapter file (preferred when meaningful divisions are known)

Create a text file with one timestamp and title per line:

```text
# Programme chapters
00:04:32  Introduction
00:11:15  Segment 1
00:19:40  Segment 2
00:28:05  Closing
```

Blank lines and lines beginning with `#` are ignored. Times may be
`HH:MM:SS`, `MM:SS`, or plain seconds. Do not add an entry at `00:00:00`;
the scripts automatically create the opening chapter.

For `encode_dvd_iso.sh`, timestamps refer to the original input timeline. If
`--start-time` trims the beginning, the script subtracts that trim from each
chapter and discards chapters outside the retained interval.

For `reauthor_dvd_iso.sh`, timestamps refer to the content as it plays in the
existing ISO.

### Automatically selected chapters

`encode_dvd_iso.sh --chapters N` searches for scene changes separated by an
interval derived from `N`. If too few suitable scene changes are found, it
falls back to evenly spaced chapters. `--scene-threshold` controls scene-change
sensitivity; a lower value detects more changes.

`reauthor_dvd_iso.sh --chapters N` simply creates evenly spaced chapters.

## 2. Encode and author the initial ISO

Basic use with a chapter file:

```bash
./encode_dvd_iso.sh capture.avi --chapter-file chapters.txt
```

Use automatic chapters and mask eight pixels of VHS head-switching noise:

```bash
./encode_dvd_iso.sh capture.avi \
    --chapters 20 \
    --head-switch-pixels 8 \
    --scene-threshold 0.30
```

Trim unwanted material while keeping chapter-file timestamps on the original
input timeline:

```bash
./encode_dvd_iso.sh capture.avi \
    --start-time 00:00:10 \
    --end-time 01:30:00 \
    --chapter-file chapters.txt
```

The script displays a pre-flight summary and waits for confirmation before the
encode. Its output ISO is named from the input stem and the current timestamp:

```text
<input-stem>_YYYYMMDD_HHMMSS.iso
```

The intermediate VOB and `VIDEO_TS` working directory are removed after the
ISO is created.

For an unattended run, pass `--yes` to accept the pre-flight summary without
reading from the terminal. This is separate from `--force`: `--force` permits
replacement if an output for the same timestamp already exists, while `--yes`
permits the encode to begin without confirmation.

Encoding applies one fixed filter chain, tuned for VHS:

- light temporal/spatial denoising with `hqdn3d`;
- mild sharpening with `unsharp`;
- Lanczos scaling to 720x480;
- source-derived sample aspect ratio, defaulting to NTSC DV 8:9;
- a black mask over the bottom 8 pixels, or the number given with
  `--head-switch-pixels`.

`--head-switch-pixels` must be even.

### Custom chapter and trim settings

For 20 target chapters, an eight-pixel bottom mask, and a more sensitive scene
threshold of 0.30, use the options below. Add `--start-time` to discard
unwanted material at the beginning:

```bash
./encode_dvd_iso.sh path/to/capture_1.avi \
    --chapters 20 --head-switch-pixels 8 --scene-threshold 0.30

./encode_dvd_iso.sh path/to/capture_2.avi \
    --chapters 20 --head-switch-pixels 8 --scene-threshold 0.30 \
    --start-time 00:00:10
```

## 3. Inspect the ISO before burning

Open the ISO in a DVD-capable player and check:

- beginning and end of the retained programme;
- aspect ratio and field motion;
- audio synchronization;
- head-switching mask;
- chapter positions and navigation.

Use the actual ISO path printed by the encoder. For example, VLC can open
it directly:

```bash
dvd_iso="capture_20260328_200000.iso"
vlc "$dvd_iso"
```

If the chapters need changing, follow the optional correction step below.
Otherwise, burn the inspected ISO in step 5.

## 4. Optional: correct chapters without re-encoding

If the video and audio are satisfactory but the chapters need correction,
reauthor the ISO:

```bash
./reauthor_dvd_iso.sh "$dvd_iso" \
    --chapter-file corrected_chapters.txt
```

Or create equally spaced chapters:

```bash
./reauthor_dvd_iso.sh "$dvd_iso" --chapters 20
```

The default output is `<input-stem>_reauthored.iso`; use `--output FILE` to
choose another path and `--force` to allow replacement. Pass `--yes` for an
unattended run. It skips confirmation prompts but does not imply `--force`; if
the output exists, the run refuses it rather than prompting or replacing it.

Reauthoring mounts the source ISO read-only with `sudo`, concatenates its
content VOBs, and constructs a new, simple DVD title with the requested chapter
positions. The MPEG streams are copied without an FFmpeg encode. Menus and the
original DVD navigation structure are not preserved. This is intended for the
single-title ISOs produced by `encode_dvd_iso.sh`, not arbitrary commercial or
multi-title DVDs.

After reauthoring, select the corrected output and inspect it again before
burning. The variable below selects that same ISO for burning and verification:

```bash
dvd_iso="${dvd_iso%.iso}_reauthored.iso"
vlc "$dvd_iso"
```

## 5. Burn the DVD

```bash
./burn_dvd.sh "$dvd_iso"
```

The script selects the first `/dev/sr*` device reported as DVD-capable, falling
back to `/dev/sr0`. Pass `--device /dev/srN` to name a drive instead, which is
worth doing whenever more than one optical drive is attached. It shows the
selected device and asks for confirmation before calling `growisofs`. The
operation writes permanently to the inserted disc, finalizes it for
compatibility, and leaves the tray closed.

## 6. Verify the physical disc

```bash
./verify_dvd.sh "$dvd_iso"
```

The verifier can eject and reload the disc, waits for readable media, hashes
the source ISO, reads exactly the ISO-sized number of 2048-byte sectors from
the disc, and hashes those bytes. Reading only that many sectors is what makes
the comparison possible at all: a burned disc is padded beyond the image, so
hashing the whole device would never match. `--device /dev/srN` names a drive
instead of discovering one, as with `burn_dvd.sh`. Matching MD5 values establish
that the bytes recorded on the disc match the ISO; they do not replace the
visual and playback checks performed before burning.

## Dependencies

On Ubuntu, install the tools used across the complete workflow:

```bash
sudo apt install ffmpeg bc dvdauthor genisoimage dvd+rw-tools util-linux coreutils eject
```

`reauthor_dvd_iso.sh` also needs `sudo` permission to mount and unmount a loop
device. Drive detection uses `udevadm`, normally supplied by the system's udev
package.

## Typical workflow summary

```text
capture video
    |
    v
encode_dvd_iso.sh  --chapter-file FILE or --chapters N
    |
    +--> inspect ISO
    |
    +--> reauthor_dvd_iso.sh     optional chapter correction, no re-encode
    |         |
    |         +--> inspect corrected ISO
    v
burn_dvd.sh
    |
    v
verify_dvd.sh
```
