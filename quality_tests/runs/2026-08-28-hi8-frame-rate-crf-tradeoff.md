# Hi8 distribution frame-rate and CRF tradeoff — 2026-08-28

## Conclusion

For these Hi8-over-DV distribution copies, **60000/1001 fps at CRF 23** is a
reasonable default when compact output is the priority. Retaining field-rate
motion increased the size of the 22-video collection by only 11.12%, while
changing one 60fps encode from CRF 23 to CRF 20 increased its size by
83.86%. The frame-rate choice therefore has a much smaller storage consequence
than the CRF choice.

CRF 20 remains the higher-fidelity option. On the complete 2:03:09
video it improved mean VMAF by 4.23 points, but labelled side-by-side and wipe
review did not reveal a visible difference, including the sections ranked
highest by VMAF difference, motion, and fine detail. That visual result applies
to this video and viewing setup; it is not proof that CRF 20 and CRF 23 are
always indistinguishable.

The original DV remains the preservation source. These recommendations concern
H.264 distribution copies, not replacement preservation masters.

## What the frame-rate choice means

NTSC DV stores approximately 29.97 interlaced frames per second, with two
fields captured at different times. `bwdif` mode 1 produces approximately
59.94 progressive frames per second so that both field times remain represented.
Mode 0 produces approximately 29.97 progressive frames per second and therefore
does not preserve the same temporal sampling.

The 60fps output is not evidence that the DV contained 59.94 complete
progressive pictures. It is a progressive representation of its 59.94
time-separated fields. This can make pans, zooms, handheld movement, and moving
subjects look smoother. Static and slow material may show little visible
difference.

## 30fps versus 60fps collection-size result

The comparison paired the current 60fps and 30fps outputs for each matching
source. All 22 pairs used the `hi8dv` profile,
CRF 23, an 8-pixel bottom mask, 1x dimensions, and the `slower` x264 preset.
The requested output cadence selected the matching profile variant: 30fps used
`hqdn3d=2:3:5:5`, while 60fps used the lower field-rate temporal
strength `hqdn3d=2:3:2.5:2.5`. The result therefore measures the two intended
production configurations, not frame rate in isolation with an otherwise
identical filter chain.

| Collection statistic | Increase / 30fps size | Percentage increase |
|---|---:|---:|
| Minimum observed percentage | 34.2 MiB / 558.0 MiB | 6.12% |
| Maximum observed percentage | 306.2 MiB / 2,154.4 MiB | 14.21% |
| Median percentage | Central pairs: 208.5 MiB / 1,806.3 MiB and 157.0 MiB / 1,338.4 MiB | 11.64% |
| Unweighted mean of the 22 percentages | Each video uses its own 30fps baseline | 11.03% |
| Whole collection, weighted by file size | 3.95 GiB / 35.54 GiB | 11.12% |

The 30fps files totalled 35.54 GiB and the 60fps files totalled 39.49 GiB.
The median is the midpoint of the two central percentage observations, which
is why it has two underlying size comparisons. The unweighted mean likewise
has no single size denominator: it gives every video equal weight. The
whole-collection row is the total increase divided by the total 30fps size.
The modest increase is expected: adjacent field-rate frames are closely
related, so H.264 can predict the additional frames efficiently. Doubling the
frame count does not imply doubling the encoded size.

This is a size comparison, not an objective quality score. Conventional
full-reference VMAF cannot directly rank 30fps and 60fps versions without a
cadence conversion, and that conversion would partly determine the result.
Motion should instead be judged visually using representative moving scenes.

## CRF 20 versus CRF 23 complete-video result

The 60fps CRF encodes of
`tape1.dv` were measured over all 442,930 output
frames. Both candidates were compared with an in-memory reference made from
the source DV using the same current field-rate `hi8dv` filtering and
8-pixel mask.

| CRF | File size | Mean VMAF | VMAF 5th percentile | Mean SSIM | Mean PSNR-Y |
|---:|---:|---:|---:|---:|---:|
| 20 | 4.677 GiB | 95.6136 | 89.3798 | 0.977021 | 36.346 dB |
| 23 | 2.544 GiB | 91.3839 | 83.9996 | 0.966232 | 34.648 dB |

Relative to CRF 20, CRF 23:

- saved 2.133 GiB, or 45.61%;
- reduced mean VMAF by 4.23 points;
- reduced fifth-percentile VMAF by 5.38 points; and
- showed no visible difference in the reviewed highest-difference,
  highest-motion, or highest-fine-detail sections.

Expressed in the other direction, selecting CRF 20 instead of CRF 23 increased
this file's size by 83.86%. CRF is logarithmic and content dependent, so this
percentage should not be treated as a fixed conversion for every recording.

## Supporting short-sample CRF sweep

A controlled distribution sweep tested 20 six-second Hi8/DV samples.
Its mean video-only results were:

| CRF | Mean VMAF | Mean video size per hour |
|---:|---:|---:|
| 16 | 98.69 | 4.83 GB |
| 18 | 97.45 | 3.41 GB |
| 20 | 95.40 | 2.28 GB |
| 22 | 92.59 | 1.47 GB |
| 23 | 90.98 | 1.17 GB |

That sweep supports the same general tradeoff: lower CRF retains progressively
more fidelity, but storage rises rapidly. It used a controlled distribution
reference and the `slow` preset, rather than the exact complete-video
production run above, so its absolute sizes should be used as comparative
estimates rather than predictions for a particular tape.

See
[the complete CRF sweep](../crf/runs/2026-08-14-hi8-distribution-sweep.md)
for its method, per-sample scope, and limitations.

## Practical choices

| Priority | Suggested setting | Reason |
|---|---|---|
| Compact distribution copies | 60fps, CRF 23 | Preserves field-rate motion; the tested full-video CRF difference was not visible, and storage is much lower than CRF 20. |
| More conservative distribution copies | 60fps, CRF 20 | Preserves field-rate motion and stays objectively closer to the processed reference, at substantially greater size. |
| Smallest files where motion smoothness is unimportant | 30fps, CRF 23 | Saves about 11% over 60fps for this collection, but discards field-rate temporal presentation. |

There is little reason to choose 30fps solely to save space in this collection:
its median saving was only 10.43% relative to the corresponding 60fps size.
The meaningful reason to choose it would be a deliberate preference for 30fps
presentation or compatibility with a playback target that does not handle
59.94fps well.

The CRF decision is less absolute. CRF 23 is supported by the user's visual
review of this complete video; CRF 20 buys measurable headroom and is safer if
future displays, processing, or different material could expose compression
loss. Preserve the original DV either way so another distribution encode can
be made later.

## Production examples

Compact 60fps Hi8 distribution copy:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type hi8 --scale 1 --frame-rate 60 --crf 23 --audio aac \
    /path/to/capture.dv
```

More conservative CRF 20 counterpart:

```bash
./video_processing/batch_enhance_video.sh \
    --source-type hi8 --scale 1 --frame-rate 60 --crf 20 --audio aac \
    /path/to/capture.dv
```

Use the same audio choice in an A/B test. PCM versus AAC changes total file
size independently of the video frame-rate and CRF decisions discussed here.
