# Quality tests

These tests compare processed copies with a reference video to help choose
encoding settings. CRF (Constant Rate Factor) is the compression-quality
setting: lower values generally retain more detail and make larger files.
VMAF (Video Multi-Method Assessment Fusion), PSNR (Peak Signal-to-Noise Ratio)
and SSIM (Structural Similarity) measure picture similarity; SI (Spatial
Information) describes fine-detail activity. Scores depend on the reference
and comparison settings and do not replace watching the results. See
[video terms](../docs/video-terms.md) for these and other abbreviations.

`libexec/` holds implementation helpers, not commands. `full_video_objective_report.sh`
calls `libexec/analyze_full_video_detail.py` for its per-frame detail analysis and
`libexec/render_full_video_objective_report.py` to write the HTML report; neither is
meant to be run directly, and neither has a stable interface of its own.

Run the commands below from the repository root.

## Complete-video Hi8 objective report

`full_video_objective_report.sh` measures complete 60fps Hi8
distribution outputs against the original DV and creates a retained HTML
report. The source is decoded from its beginning and receives the same
field-rate `hi8dv` filters and bottom mask in memory. It is not modified.

Compare two encodes of another Hi8 capture:

```bash
./quality_tests/full_video_objective_report.sh \
    /path/to/original-hi8-capture.dv \
    /path/to/crf20.mp4 \
    /path/to/crf23.mp4
```

Choose a stable report name when the results will be retained:

```bash
./quality_tests/full_video_objective_report.sh \
    --output-dir "$HOME/VideoPreservation/non-ai/hi8-crf20-vs-crf23" \
    /path/to/original-hi8-capture.dv \
    /path/to/crf20.mp4 \
    /path/to/crf23.mp4
```

The report directory contains `report.html`, a manifest, and one full
per-frame libvmaf JSON file per encoded video. It also retains
`review_sections.tsv`, which ranks ten-second windows by the paired per-frame
VMAF difference between encodes, processed-reference motion, and filtered
spatial information. `detail_activity.tsv` retains the per-frame SI and mean
luma measurements sampled at 2fps after the current `hi8dv` filter chain.
Fine-detail ranking excludes windows below mean studio-range luma 55 so dark
grain does not dominate.

If a run is interrupted, repeat the same command with `--resume`; complete
measurements are retained and an incomplete candidate is measured again.
Resume also verifies the source, mask, field order, output geometry and
cadence, and selected FFmpeg against the saved run metadata. It refuses to mix
measurements made with different settings.

To regenerate only the HTML and ranked-section TSV after a renderer update,
use the retained report artifacts directly:

```bash
./quality_tests/full_video_objective_report.sh --render-only REPORT_DIR
```

This mode performs no video probes, packet counts, decoding, or objective
measurement. Normal measurement runs use a container-declared frame count when
available; only formats without one fall back to a packet scan. Raw NTSC DV is
counted directly from its fixed 120000-byte frame structure.

The comparison requires exact 60000/1001 cadence and frame count. Outputs may
be at the source dimensions or an integer upscale; the in-memory reference is
scaled with Lanczos when needed. Hi8-over-DV defaults to bottom-field-first and
an 8-pixel source-resolution bottom mask. Use `--parity tff` or `--mask N` only
when the source or encode was made differently.

After measurement, review all retained highest-difference sections using the
original encoded files directly:

```bash
./quality_tests/review_full_video_objective_report.sh REPORT_DIR
```

The review is labelled rather than blind. It starts side by side; press `w` for
an animated wipe and `s` to return to side by side. Each section loops until
you press `n` or `p`. Use `--count 10`, `--view side`, or `--view wipe` to
change the review set or initial view.

Review motion or fine-detail rankings explicitly with:

```bash
./quality_tests/review_full_video_objective_report.sh --category motion REPORT_DIR
./quality_tests/review_full_video_objective_report.sh --category detail REPORT_DIR
```

## Temporal denoise calibration

`temporal_denoise/test_temporal_denoise.sh` generates short clips at several
`hqdn3d` temporal strengths so flicker reduction can be judged against motion
smearing before a value is committed to `enhance_video.sh`'s profile table.
Deinterlace, spatial denoise, and sharpen are held fixed so temporal strength is
the only variable.

```bash
./quality_tests/temporal_denoise/test_temporal_denoise.sh --help
```

Two things to know before trusting its output:

- **It duplicates profile values.** To hold everything but temporal strength
  fixed, it copies settings from `video_processing/enhance_video.sh`'s
  `PROFILES_60FPS` table rather than reading them from it. Check the two agree
  before acting on a comparison; nothing detects the drift for you.
- **It is a calibration aid, not a pipeline stage.** Its own header calls it a
  throwaway testing tool: it writes no archival output, tracks no state, and
  deliberately skips `enhance_video.sh`'s full interlace detection in favour of
  shortcuts that suit this project's sources.

Record the value a comparison settles on under [`runs/`](runs/), so the decision
survives independently of the tool that produced it.

For shorter CRF sweeps, see [crf/README.md](crf/README.md).

For the measured storage and quality tradeoff among 30fps, 60fps, CRF 20, and
CRF 23 Hi8 distribution outputs, see
[the Hi8 frame-rate and CRF tradeoff report](runs/2026-08-28-hi8-frame-rate-crf-tradeoff.md).
