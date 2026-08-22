# How `fix_enhanced_audio_sync.sh` decides

`fix_enhanced_audio_sync.sh`, at the top of the repository, measures the audio
offset of a deinterlaced copy of a DV capture and, with `--apply`, corrects it.
Its `--help` gives the usage; this page explains how it reaches a verdict.

## The two acceptance paths

The tool will only correct a file when it is confident about the offset, and
there are two independent ways to reach that confidence. They are not
interchangeable, and the distinction matters when reading a verdict.

**Direct (`basis=margin`).** The winning offset's SSIM lead over the
second-best clears `--min-margin` (default `.010`). The picture match alone is
strong enough to decide.

**Count plus window agreement (`basis=count+window-agreement`).** Used when the
margin is too small to decide on its own. If the total frame-count delta agrees
exactly with the winning offset, three consecutive `--sample-seconds` windows
are scanned; the result is accepted only if all three pick that same offset and
each clears `--consensus-min-margin` (default `.002`).

Two things about the second path are easy to misread:

- **It does not honour `--min-margin`.** It can accept a result that threshold
  rejected. The frame-count agreement is the substantive evidence; the
  unanimity across windows is only supporting.
- **`--consensus-min-margin` is a floor, not a margin test.** It exists to stop
  three essentially tied windows from being counted as agreement.

`--sample-seconds` changes both what is sampled and, through the second path,
the verdict itself.

Anything that satisfies neither path is refused rather than guessed at.

## What the analysis assumes

It assumes the derived file was produced by field-rate deinterlacing (`bwdif
mode=1`) of an interlaced source — two output pictures per source picture — and,
for raw NTSC `.dv` input, the 120000-byte DV frame size. Sources outside that
contract are rejected by the confidence checks rather than silently
mis-corrected.

## Pairing and format scope

Pairing matches each derived file against the sources that actually exist
rather than parsing its name: the source whose filename stem is the longest
prefix of the derived filename wins, and the prefix must end on a name
boundary. No suffix convention is assumed.

Batch mode considers `ENHANCED_DIR/*.mp4` only. The analysis needs a reported
video frame count, which MP4 provides and Matroska frequently does not, so
derived `.mkv` files are out of scope for both modes.

## `--count-divergence-tolerance`

Allowed disagreement, in frames, between the total frame-count delta and the
SSIM leading offset before a result is rejected (default `2`). It covers files
that carry leading duplicate pictures *and* separately differ by a picture
elsewhere, at a location this check does not determine. Pass `0` to require
exact agreement.
