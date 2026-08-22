# Hauppauge 610 USB capture: evaluation notes

These notes describe April 2026 tests of a Hauppauge 610 USB Live Digitizer
and a Sony DCR-TRV330/FireWire capture path. The source was high-motion VHS
footage with bright, reflective areas.

The strongest observations concern the VCR's clipping and signal quality.
The tests do **not** establish which capture device is better overall.

## Before capturing a tape

1. Select the connection and open the
   [input monitor](#monitor-hauppaugesh--pre-capture-input-monitor) before
   recording. From the repository root, run:

   ```bash
   capture/Hauppauge610/monitor-hauppauge.sh --svideo
   ```

   Use `--composite` instead for that connection. Confirm that the selected
   input shows the deck's picture, then close the monitor before recording.
2. Make a short capture and verify picture, sound, control values, duration
   and recording-monitor behavior before committing to a full tape.
   `capture-hauppauge.sh` has not been fully validated on the physical device
   with all its capture-directory, V4L2 control, reset/read-back and validation
   features used together. See [capture options](#capture-options).

## Histogram limits

A histogram of encoded luma must use `extractplanes=y` to preserve the sample
values. Converting with FFmpeg's `format=gray` rescales studio swing to full
range (×255/219). Integer rounding in that conversion creates gaps in the
histogram, including an apparent repeating seven-value pattern.

Some of the evaluation histograms used that rescaling method. Their gaps are
measurement artifacts and provide no evidence of quantisation errors in the
Hauppauge's cx231xx ADC. The reported contrast with smooth TRV330/Philips
histograms is not reliable evidence of a device difference either.

`vhs_quality.sh` uses `extractplanes=y`. A device comparison needs matched
captures measured with that method. Whether the Hauppauge has any separate
quantisation artifact remains unestablished.

## JVC HR-S2911U clipping

The evaluation attributed highlight clipping to the JVC VCR, before the
signal reached the capture device:

- A large spike at the clipping ceiling appeared through both S-video and
  composite capture paths.
- Lowering Hauppauge brightness moved the spike to a lower value rather than
  recovering the lost highlight detail.
- Paired-frame clipping analysis found more frames clipping on the JVC
  S-video path alone than on the Sony SLV-N60 composite path.

### S-video and composite observations

For the tested tape, the reported composite clipping was worse than S-video:

| Capture path | Reported Y=255 spike |
|---|---|
| JVC composite → Hauppauge | 11.23% |
| JVC S-video → TRV330 | 7.54% |
| JVC S-video → Hauppauge, brightness 110 | About 3% |

These figures are observations from the evaluation, not a controlled ranking
of the capture devices. Lower brightness pulls the clipping ceiling below
255, so the smaller Y=255 count does not demonstrate recovered headroom. The
histogram-method limits above also apply to the quantisation claims.

### Brightness controls

The cx231xx V4L2 brightness control was tested at 128, 110 and 100. Reducing
brightness lowered the mean luma but did not recover highlight detail.

At brightness 110, shadow crush was severe: mean YAVG was 109 against a
128–132 target, and 70,129 of 70,130 frames contained pixels at or below black
level. The repeating gaps in those histograms do not establish an additional
brightness-induced hardware defect.

## Chroma and the choice of capture path

The Hauppauge captures 4:2:2, while NTSC DV uses 4:1:1. The former retains more
horizontal chroma resolution in principle, but these tests do not measure how
much benefit it provides on a clean source.

The JVC's clipping and the cleaner signal from the Sony SLV-N60 are findings
about the **VCRs**. They do not establish a Hauppauge-versus-TRV330 advantage.
For this tape, the chosen path was:

**Sony SLV-N60 → composite video → Sony DCR-TRV330 → FireWire (DV)**

The Sony VCR path had less clipping in the evaluation; a Philips capture
showed a Y=255 spike of about 3.5%. The choice accepts DV's 4:1:1 chroma and
lossy compression. It is specific to the tested tape and equipment.

To compare the capture devices themselves, use a source/VCR combination that
does not clip, keep conditions matched, and measure unscaled luma. The
Hauppauge's 4:2:2 FFV1 path merits evaluation under those conditions. See
[Chroma handling](../docs/Chroma_Handling.md) for the distinction between
lossless encoding and chroma subsampling.

## monitor-hauppauge.sh — pre-capture input monitor

`monitor-hauppauge.sh [--svideo|--composite]` opens a live monitor window from
the Hauppauge 610 and records nothing. Use it before committing to a tape, to
confirm the deck is producing a picture and that the input you are about to
capture from is the one carrying it. With neither flag it asks which input to
use.

`capture-hauppauge.sh` runs its own monitor window *while* recording, so this is
not a duplicate of that: it is the check you make before there is anything to
record.

## capture-hauppauge.sh Notes

### Validation status

Follow the [pre-capture checks](#before-capturing-a-tape), including a short
test recording, before relying on this script for an important tape.

### Capture options

The capture script supports:

- `--composite` / `--svideo` flags to select the input (or prompts interactively)
- `--brightness N` to set the V4L2 brightness control (0-255, expected
  USB-Live2 default 129)
- `--contrast`, `--saturation`, `--hue`, `--gamma`, and `--sharpness`
- `--output-dir DIR` to specify the output directory

Every capture resets all six controls to the selected values, then reads them
back from the device. Non-default values and the input type are embedded in the
output filename. This prevents a control retained from an earlier run from
silently contaminating a later default capture, and prevents a rejected request
from being recorded as though it succeeded.

At startup, the script queries the attached driver's minimum, maximum,
and default for every control. Unspecified controls use those live defaults;
explicit values are checked against the live ranges. The expected USB-Live2
values remain documented in the script so a driver-default change produces a
visible warning rather than silently changing capture behavior.

Output is FFV1 lossless in MKV container, yuv422p, studio-swing (tv) colour
range. Verified with ffprobe `color_range=tv`.
