# Hi8 distribution CRF sweep — 2026-08-14

## Purpose and conclusion

This run compared H.264 distribution encodes at CRF 16, 18, 20, 22, and 23
using two tapes' general footage and chapters likely to be shared. The
result supports **CRF 20 as the default for conventional distribution copies**.
CRF 18 is a higher-quality, substantially larger alternative; CRF 22 and 23
lose noticeably more objective quality.

## Method

- Tool: `crf_quality_test.sh`
- 20 independently selected six-second clips; 100 total encodes
- CRFs: 16, 18, 20, 22, 23; x264 preset: `slow`
- Input: original NTSC DV captures
- Processing: bottom 8 pixels masked; BFF DV deinterlaced to 60000/1001 fps
- Reference: lossless FFV1 from the same distribution-processing path
- Metrics: VMAF, PSNR, and SSIM
- Alignment: frame ordinal after `setpts=N/(rate*TB)` normalization
- Validation: identical dimensions, normalized rate, and exactly 360 frames
  in every reference/candidate pair
- FFmpeg: VMAF-enabled FFmpeg build supplied to `crf_quality_test.sh`

Every sample completed successfully with no alignment or frame-count failures.
Test MP4s intentionally contained no audio, so sizes are video-only.

The sweep encoded candidates with x264 preset `slow`, while the production
`create_daily_dv_distribution.sh` default is `slower`. At a fixed CRF, the
production preset is expected to achieve modestly better compression
efficiency at the cost of more encoding time. This mismatch runs in the
conservative direction for the report: shipped CRF 20 output should be at
least as favorable as the tested candidate, although no exact pixel-by-pixel
ordering is implied.

The default `vmaf_v0.6.1` model was evaluated at native output resolution.
VMAF is used here for relative ranking under one controlled workflow; values
such as 95 are internal screening thresholds, not calibrated guarantees of
perceptual quality for this material. Candidates are compared with a lossless
processed reference.

## Samples

| Label | Source DV | Start |
|---|---|---:|
| `tape1_a` | `tape1.dv` | 00:07:00 |
| `tape1_b` | `tape1.dv` | 00:22:00 |
| `tape1_c` | `tape1.dv` | 01:00:00 |
| `tape1_d` | `tape1.dv` | 01:42:30 |
| `tape2_a` | `tape2.dv` | 00:06:00 |
| `tape2_b` | `tape2.dv` | 00:40:00 |
| `tape2_c` | `tape2.dv` | 01:10:00 |
| `tape2_d` | `tape2.dv` | 01:35:00 |
| `chapter_01` | `tape1.dv` | 00:26:15 |
| `chapter_02` | `tape1.dv` | 00:46:40 |
| `chapter_03` | `tape1.dv` | 01:47:50 |
| `chapter_04` | `tape2.dv` | 00:15:25 |
| `chapter_05` | `tape2.dv` | 00:27:40 |
| `chapter_06` | `tape3.dv` | 00:16:30 |
| `chapter_07` | `tape3.dv` | 00:36:10 |
| `chapter_08` | `tape3.dv` | 00:44:50 |
| `chapter_09` | `tape4.dv` | 00:10:00 |
| `chapter_10` | `tape5.dv` | 01:53:10 |
| `chapter_11` | `tape6.dv` | 01:43:50 |
| `chapter_12` | `tape6.dv` | 01:51:10 |

Chapter-based samples start shortly after their associated marker to avoid a
transition or tape boundary. Eight general samples are spread through both
tapes.

## Selecting future samples

For a more deliberately selected repeat, use a stratified set rather than
choosing only the cleanest or most visually appealing scenes. Include several
clips from each important source type and cover these characteristics:

- faces and skin tones, especially medium and close shots;
- camera pans, handheld movement, and people moving through the frame;
- fine detail such as hair, grass, foliage, patterned clothing, and buildings;
- low-light indoor scenes and visibly noisy footage;
- bright outdoor scenes, high contrast, and saturated colours;
- relatively static, clean scenes that should compress easily;
- difficult analog material with ordinary tape noise, but without a major
  dropout that would dominate the metric; and
- a mixture of wide, medium, and close framing from different tapes and years.

Six to ten seconds per sample is normally sufficient. Start several seconds
inside a chapter and avoid fades, cuts, blank tape, title screens, tracking
errors, and scene changes within the sample unless those transitions are
specifically being evaluated. Use the same duration, processing, mask, encoder
preset, and CRF list for every sample. Record the source filename, exact start
time, reason for selecting the scene, and any unusual visual condition.

Retain some random samples alongside the selected difficult scenes. The random
set estimates typical results, while the selected set exposes worst cases and
guards against choosing a setting that works well only on easy footage. About
20–30 total samples, balanced across the categories above, should provide a
useful follow-up without making the test unnecessarily large.

## Aggregate results

| CRF | Mean VMAF | Median VMAF | Minimum | Maximum | Mean PSNR | Mean SSIM | Mean bytes/6 s | Video GB/hour |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 16 | 98.687601 | 98.698354 | 94.996836 | 99.845350 | 41.014322 | 0.976175 | 8,053,866 | 4.83 |
| 18 | 97.449867 | 97.344606 | 93.111833 | 99.440400 | 39.608543 | 0.968740 | 5,675,133 | 3.41 |
| 20 | 95.398786 | 95.275974 | 90.925978 | 98.706142 | 38.330229 | 0.960465 | 3,798,274 | 2.28 |
| 22 | 92.589657 | 92.700175 | 88.815941 | 97.164499 | 37.206148 | 0.951487 | 2,444,192 | 1.47 |
| 23 | 90.982068 | 91.117326 | 87.727965 | 95.987042 | 36.703961 | 0.946778 | 1,942,287 | 1.17 |

GB/hour is the mean six-second size multiplied by 600, in decimal GB. Audio
and container overhead will add a small amount.

## Tradeoffs

- CRF 18 → 20 saved 33.79% on average and reduced VMAF by 2.051 points.
- CRF 20 → 22 saved another 36.21% and reduced VMAF by 2.809 points.
- CRF 20 → 23 saved 49.36% and reduced VMAF by 4.417 points.
- 13/20 CRF 20 samples scored VMAF 95 or higher.
- Only 2/20 CRF 22 samples and 1/20 CRF 23 samples reached VMAF 95.

These measurements apply to DV-to-H.264 distribution.

The chaptering workflow later updates MP4 chapter metadata with stream copy
(`-c copy`), so it does not introduce another video generation. CRF 20 is the
only lossy video encode in that conventional distribution path.

## Reproducing a sample

Run this from the directory containing `crf_quality_test.sh`:

```bash
./crf_quality_test.sh \
  /path/to/tape1.dv \
  --start 420 --duration 6 --crfs 16,18,20,22,23 --preset slow \
  --output-dir /tmp/crf-sweep/tape1_a
```

Its outputs are the lossless processed reference, one `distribution.mp4` per
CRF, and `results.tsv`, all beneath the specified output directory.

The run artifacts were written beneath `/tmp/crf-sweep-20260814`.
Because `/tmp` is temporary, this report is the durable record of the run.
