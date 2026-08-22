# CRF quality testing

CRF means Constant Rate Factor, the video compression-quality setting.
Lower values generally retain more detail and make larger files; higher
values save space with more loss. The tests help choose that tradeoff for
your footage. See [video terms](../../docs/video-terms.md) for VMAF, PSNR,
SSIM, colour sampling and timestamps used in the results.

Run the commands below from the repository root. Use one command to compare
conventional distribution encodes:

```bash
./quality_tests/crf/crf_quality_test.sh VIDEO [OPTIONS]
```

Select a representative part of a long video; the default segment is 30
seconds:

```bash
./quality_tests/crf/crf_quality_test.sh capture.dv --start 00:12:30 --mask 8
```

If `VIDEO` is already a short test clip, omit `--start`:

```bash
./quality_tests/crf/crf_quality_test.sh prepared-test-clip.mkv --crfs 16,18,20,23
```

The default `distribution` workflow creates a lossless processed reference
and H.264/yuv420p encodes at each CRF. DV input is automatically treated as
bottom-field-first and deinterlaced at field rate. No bottom mask is applied
unless you give `--mask N`; `--mask 8` covers an analog tape's head-switching
noise, as in the example above.

Every result must have identical dimensions, encoded cadence, and frame count.
VMAF, PSNR, and SSIM rebuild both timelines from decoded frame ordinal zero,
preventing positive PTS or MP4 edit lists from shifting comparisons. Results
are printed and saved as `results.tsv` alongside the generated files.
VMAF receives matched YUV 4:2:0 inputs because the default model is luma-based;
PSNR and SSIM receive YUV 4:4:4 conversions so candidate chroma-subsampling
loss remains part of those measurements.

The tool uses the first `ffmpeg` on `PATH` by default. That build must include
the `libvmaf` filter. A site-specific build can instead be selected with:

```bash
./quality_tests/crf/crf_quality_test.sh input.dv --ffmpeg /path/to/vmaf-enabled-ffmpeg
```

`FFMPEG_VMAF` provides the same site-level default without putting its path in
the repository. An explicit `--ffmpeg FILE_OR_DIRECTORY` takes precedence.

## Interpreting results

Candidates are measured against a lossless processed reference. The default
`vmaf_v0.6.1` model is used at native test resolution, so threshold counts are
screening aids rather than calibrated perceptual grades. Relative deltas within
one sweep are the useful measurement. Chapter insertion uses stream copy and
adds no video generation.

## Visual review of low-scoring samples

Use `review_crf_samples.sh` on a completed results directory to inspect the
lowest-VMAF samples side by side. The current segment loops continuously until
you explicitly advance it, and both encodes share one mpv playback clock.

```bash
./quality_tests/crf/review_crf_samples.sh RESULTS_DIR
```

The defaults compare CRF 20 on the left with CRF 23 on the right, rank samples
by CRF 23 VMAF, and show the five lowest scores. Press Space to pause both,
`r` to replay, `n` to advance, `p` to go back, or `q` to quit. Use `--count 0`
to review every complete sample pair. The comparison window uses approximately
95% of the monitor width and 90% of its height.

For a blind test, assignments are randomized and shown only as A (left) and B
(right). Press `1` if A looks better, `2` if B looks better, or `0` when there
is no detectable difference. Assignments and responses are revealed only after
the review and saved as TSV:

```bash
./quality_tests/crf/review_crf_samples.sh --blind --count 1 --trials 10 RESULTS_DIR
```

Assignments are balanced within each sample when the trial count is even. For
odd counts, parity continues across sample boundaries, so even `--trials 1`
alternates which CRF appears on the left instead of fixing one CRF to one side.
Directories whose sample name contains `.failed-*` are excluded structurally
from visual review even if they contain partial or apparently valid artifacts.

Add `--wipe` to replace the half-width panes with a full-frame animated blind
wipe. The boundary sweeps automatically from left to right with the video and
repeats when the clip loops. Space pauses both video and boundary; Left/Right
seek by 5% of the clip to move the boundary directly without restarting mpv.
A small white marker at the bottom shows the boundary position without placing
a distracting blade through the picture. The area left of the marker is A and
the area right of it is B.

When another process is using the GPU, use software video output and optionally
slow playback to reduce dropped frames:

```bash
./quality_tests/crf/review_crf_samples.sh --blind --wipe --software-render --speed 0.5 \
    --count 1 --trials 10 RESULTS_DIR
```

## Conclusions from testing

These are the durable results of CRF sweeps run during 2026-08. The per-video
sample reports they were derived from are not retained here.

### Distribution: CRF 20

Two independent sample sets were swept at CRF 16, 18, 20, 22, and 23: 20
Hi8 segments from six tapes, and 27 fixed-seed random Digital8
segments tested without a bottom mask. Both support **CRF 20 as the
distribution default**, averaging VMAF 95.09 at approximately
1.83 GB of video per hour on Digital8 material. CRF 18 is a higher-quality,
substantially larger alternative; CRF 22 and 23 lose noticeably more objective
quality.
