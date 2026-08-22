# Video Capture for Preservation and Enhancement

Capture should preserve what is on the tape before editing or AI enhancement.
The best settings depend on whether the source is already digital, is played in
a Digital8 camcorder, or is digitized through an analog capture device. There is
no single capture chain that is best for every tape.

DV is the digital video format used by MiniDV and Digital8. **Passthrough**
means a camcorder converts an external analog signal to DV and sends it to
the computer without recording it to tape first. FireWire, i.LINK and IEEE
1394 are names for the same connection. See the
[video glossary](../docs/video-terms.md) for formats and capture terms.

## Start a capture

Before starting a full tape:

1. Complete the [installation steps](../README.md#getting-started) and install
   the extra packages for your capture device.
2. Choose a connection using the sections below. For FireWire, check
   [camcorder compatibility](digital8/README.md#camcorder-compatibility) and
   configure the playback equipment; the tested Sony model has a
   [settings guide](docs/Sony_DCR-TRV330_Settings.md). For VHS passthrough,
   also check the [VCR settings](docs/vhs_to_dv/).
3. For Hauppauge, follow the
   [pre-capture checks](Hauppauge610/HAUPPAUGE_CAPTURE_NOTES.md#before-capturing-a-tape),
   including the input monitor and short test recording. For FireWire, make
   a short test recording too, and check picture, sound and the capture log
   before capturing the full tape.

After these checks, run the appropriate command from the repository root:

| Source and connection | Command |
|---|---|
| Native Digital8 or MiniDV over FireWire | `capture/digital8/capture_tape.sh -t dv tape-01` |
| Video8 or Hi8 playing in a compatible Digital8 camcorder | `capture/digital8/capture_tape.sh -t hi8 tape-01` |
| VHS through a camcorder's analog-to-DV passthrough | `capture/digital8/capture_passthrough.sh vhs-01` |
| VHS through a Hauppauge USB-Live2 | `capture/Hauppauge610/capture-hauppauge.sh vhs-01` |

The scripts print the capture directory and log path. By default they write
under `~/VideoPreservation/captures/`; FireWire captures are raw `.dv`, and
Hauppauge captures are `.mkv` containers holding losslessly compressed FFV1
video and uncompressed PCM sound. A new `.dv` needs no AVI conversion.
Review the log, then inspect the actual file the script reported:

```bash
ffprobe -hide_banner "/path/to/capture.dv"
dv/audit_dv_frames.py "/path/to/capture.dv"
dv/audit_dv_audio.sh "/path/to/capture-folder"
```

The DV frame audit reports counter breaks to investigate; a clean result
does not establish that the tape playback was free of visible defects.
For an MKV, start with `ffprobe` and visual review instead. Follow the
[verification steps](#verification), keep the original capture and log, then
[make a DV copy to watch or share](../video_processing/README.md#make-a-copy-to-watch-or-share)
or [process the captured MKV](../video_processing/README.md#enhance-an-existing-video).

## Preserve the native signal

- Capture at the source standard: normally 720x480 interlaced for NTSC or
  720x576 interlaced for PAL.
- Do not deinterlace, resize, denoise, sharpen, or mask during capture.
- Preserve both fields: the alternating odd/even lines of an interlaced frame
  usually show different moments. Converting them to one progressive picture
  during capture can discard half those moments of motion.
- Keep the original capture even when a smaller archival conversion or enhanced
  copy is made later.
- Record the playback deck, connection, capture device, settings, and any
  dropped-frame warnings with the capture.

## Digital8 and MiniDV transfer

For a tape already recorded as DV, transfer the DV stream over FireWire without
re-encoding. This preserves the compressed data written by the camcorder rather
than performing another analog-to-digital conversion. Use the capture scripts
under `digital8/` and audit the resulting files and capture logs before
editing or enhancement.

Some camcorders can default to 32 kHz/two-stream audio. That layout can expose
assumptions in tools expecting one 48 kHz stream. Audit old or unfamiliar
captures with:

```bash
dv/audit_dv_audio.sh /path/to/captures
```

## Digital8, Hi8, or Video8 played in a compatible Digital8 camcorder

The camcorder digitizes the analog tape internally and outputs DV over FireWire.
Leave the Time Base Corrector (TBC, which stabilizes picture timing) and
Digital Noise Reduction (DNR) enabled normally. Disable either only while
investigating a problem on a specific tape, such as suspected DNR trails on
motion. Use stereo audio and verify that the camcorder is not in its
32 kHz/two-stream audio mode.

Settings for the currently tested model are in
[the Sony DCR-TRV330 settings guide](docs/Sony_DCR-TRV330_Settings.md).
Capture with `digital8/capture_tape.sh`; use
`capture_passthrough.sh` when the camcorder
is digitizing an external analog source rather than playing its own tape.

## VHS through analog passthrough

S-Video usually avoids the composite decode/re-encode step when both the VCR and
capture chain support it, but the playback deck and the individual tape can be
more important than the connector alone. A line TBC may improve horizontal
stability; a frame synchronizer can help unstable signals, but neither should be
assumed to repair clipping or damage already present at the VCR output.

See the [camcorder settings](docs/Sony_DCR-TRV330_Settings.md) and
[VCR-specific settings](docs/vhs_to_dv/) before capturing.

## Hauppauge USB capture

The Hauppauge path can capture losslessly as FFV1 with 4:2:2 colour sampling,
retaining more horizontal colour detail than NTSC DV's 4:1:1 sampling (see
[colour sampling](../docs/video-terms.md#brightness-colour-and-picture-shape)).
It is not automatically superior: VCR clipping, signal stability, driver
settings, and the particular tape can dominate the result. Use
`Hauppauge610/capture-hauppauge.sh` and review
`Hauppauge610/HAUPPAUGE_CAPTURE_NOTES.md`, including its corrected findings,
before choosing this path.

## Verification

After capture:

1. Review the capture log for dropped frames and I/O errors.
2. Probe the file and confirm codec, dimensions, field order, frame rate, audio
   stream count, and audio sample rate.
3. Use `QualityChecks/hi8_quality.sh` or `QualityChecks/vhs_quality.sh` where
   appropriate.
4. Compare questionable transfers visually. Automated dropout detection was not
   reliable enough to replace side-by-side review with `dv/dv_annotate.sh`
   and chapter markers.
5. Preserve the untouched capture and its log before conversion or enhancement.

## Relationship to processing

Capturing is separate from processing. The tools in
[`video_processing/`](../video_processing/README.md) make copies to watch and
share; an AI upscaler, if you use one, should also start from the untouched
capture.
