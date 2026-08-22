# Digital8 distribution CRF sweep — 2026-08-15

## Purpose and conclusion

This run tested conventional H.264 distribution encodes from randomly selected
Digital8 material at CRF 16, 18, 20, 22, and 23. It complements the Hi8
distribution sweep with cleaner native Digital8 sources and uses no bottom
mask.

CRF 20 remains the best general distribution compromise. It averaged VMAF
95.09 while using about 1.83 GB of video per hour. CRF 22 and 23 save
substantial space, but their lower mean and worst-case scores make them less
suitable as the default.

## Method

- 27 independently selected eight-second clips; 135 total encodes
- Fixed selection seed: `digital8-crf-samples-20260815`
- Selection was uniform over the usable duration of every file in each day
- Five-second margins were excluded at the beginning and end of each source
- Source segments: lossless FFV1/MKV, 30000/1001 fps, bottom-field-first
- Distribution processing: field-rate BFF deinterlace to 60000/1001 fps
- Bottom mask: explicitly **0 pixels**
- Reference: lossless FFV1 output from the distribution-processing path
- Encodes: x264 preset `slow`, YUV 4:2:0, CRF 16/18/20/22/23
- Metrics: VMAF, PSNR, and SSIM using normalized frame-ordinal alignment
- Validation: every reference and candidate had matching dimensions, cadence,
  and exactly 480 frames

Lossless FFV1 segments were used instead of AVI stream-copy cuts. Fractional
AVI cuts were found to retain misleading AVI rate/header values even though
their packet counts were correct. Explicit ordinal timestamps in FFV1/MKV
remove that container ambiguity without changing image content.

The sweep encoded candidates with x264 preset `slow`, while the production
`create_daily_dv_distribution.sh` default is `slower`. At a fixed CRF, the
production preset is expected to provide modestly better compression
efficiency at the cost of more encoding time. This is a conservative mismatch:
it does not weaken the CRF 20 recommendation, though it is not a guarantee that
every production pixel will rank closer to the reference.

The default `vmaf_v0.6.1` model was evaluated at native output resolution.
Its relative ranking is useful within this controlled sweep, but absolute
values and counts above thresholds such as 95 are internal screening measures,
not calibrated perceptual grades. These candidates use a lossless processed
reference.

## Samples

| Day | Selected source | Start (seconds) | Source frames |
|---|---|---:|---:|
| `clip_01` | `clip_01.avi` | 23.061 | 240 |
| `clip_02` | `clip_02.avi` | 48.394 | 240 |
| `clip_03` | `clip_03.avi` | 14.603 | 240 |
| `clip_04` | `clip_04.avi` | 22.523 | 240 |
| `clip_05` | `clip_05.avi` | 39.637 | 240 |
| `clip_06` | `clip_06.avi` | 7.741 | 240 |
| `clip_07` | `clip_07.avi` | 15.393 | 240 |
| `clip_08` | `clip_08.avi` | 32.960 | 240 |
| `clip_09` | `clip_09.avi` | 174.464 | 240 |
| `clip_10` | `clip_10.avi` | 17.400 | 240 |
| `clip_11` | `clip_11.avi` | 61.397 | 240 |
| `clip_12` | `clip_12.avi` | 7.560 | 240 |
| `clip_13` | `clip_13.avi` | 12.631 | 240 |
| `clip_14` | `clip_14.avi` | 26.823 | 240 |
| `clip_15` | `clip_15.avi` | 52.966 | 240 |
| `clip_16` | `clip_16.avi` | 49.308 | 240 |
| `clip_17` | `clip_17.avi` | 71.647 | 240 |
| `clip_18` | `clip_18.avi` | 28.108 | 240 |
| `clip_19` | `clip_19.avi` | 20.393 | 240 |
| `clip_20` | `clip_20.avi` | 154.711 | 240 |
| `clip_21` | `clip_21.avi` | 12.127 | 240 |
| `clip_22` | `clip_22.avi` | 38.859 | 240 |
| `clip_23` | `clip_23.avi` | 9.084 | 240 |
| `clip_24` | `clip_24.avi` | 12.299 | 240 |
| `clip_25` | `clip_25.avi` | 42.423 | 240 |
| `clip_26` | `clip_26.avi` | 200.391 | 240 |
| `clip_27` | `clip_27.avi` | 51.241 | 240 |

Two requested days were unavailable from the native Digital8 source tree:

- One planned sample had no native DV file.
- Another existed only as a DVD image, not native DV.

No substitute source was used for either day.

## Aggregate results

| CRF | Mean VMAF | Median VMAF | Minimum | Maximum | Mean PSNR | Mean SSIM | Mean bytes/8 s | Video GB/hour |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 16 | 97.930705 | 98.429282 | 94.255574 | 99.801105 | 41.039626 | 0.975516 | 9,152,944 | 4.12 |
| 18 | 96.744139 | 97.005769 | 93.096262 | 99.471375 | 39.748912 | 0.969742 | 6,191,666 | 2.79 |
| 20 | 95.094803 | 94.620756 | 91.197849 | 98.655335 | 38.617054 | 0.964109 | 4,064,267 | 1.83 |
| 22 | 93.005031 | 92.321905 | 88.437325 | 97.095809 | 37.625888 | 0.958620 | 2,682,271 | 1.21 |
| 23 | 91.774777 | 91.304285 | 86.629845 | 95.872232 | 37.165102 | 0.955779 | 2,197,294 | 0.99 |

GB/hour is based on the video-only test outputs and uses decimal GB. Audio and
container overhead will add a small amount.

## Tradeoffs

- CRF 18 → 20 saved 35.78% on average and reduced VMAF by 1.649 points.
- CRF 20 → 22 saved another 35.21% and reduced VMAF by 2.090 points.
- CRF 20 → 23 saved 47.14% and reduced VMAF by 3.320 points.
- 12/27 CRF 20 samples scored VMAF 95 or higher.
- 8/27 CRF 22 samples and 5/27 CRF 23 samples scored VMAF 95 or higher.

Chapter metadata is subsequently added with stream copy (`-c copy`), so
chaptering adds no video generation. CRF 20 remains the conventional
distribution path's only lossy video encode.

The temporary segments, manifest, per-sample outputs, and individual TSV files
were written beneath `/tmp/digital8-crf-samples-20260815`.
