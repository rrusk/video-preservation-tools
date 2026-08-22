# Chroma Subsampling on a Modern Display

This note explains what 4:4:4, 4:2:2, 4:1:1, and 4:2:0 mean in terms of the
pixels ultimately shown by a modern video player, and what that means when a
capture is processed or upscaled.

## Luma and chroma

Most digital video does not store red, green, and blue independently for every
pixel. It stores:

- **Y**: luma, which carries brightness and most visible fine detail.
- **Cb and Cr**: two chroma components, which together carry colour.

A player converts Y, Cb, and Cr back to RGB before sending the picture to a
modern display. The display still receives a colour value for every output
pixel even when the video stored fewer chroma samples. The missing positions
are reconstructed by interpolation during decoding or scaling.

Consequently, chroma subsampling does not normally appear as obvious empty or
single-colour blocks. It appears as reduced colour precision: saturated edges
can look softer, colour can extend slightly beyond a sharp brightness edge,
and small coloured text or graphics can lose definition. A black-and-white
edge may remain sharp because its detail is carried primarily by luma.

## What the notation means

The notation describes how densely chroma is sampled relative to luma. Using a
720×480 stored video frame, the component grids are:

| Format | Y samples | Cb samples | Cr samples | Chroma reduction |
|---|---:|---:|---:|---|
| 4:4:4 | 720×480 | 720×480 | 720×480 | None |
| 4:2:2 | 720×480 | 360×480 | 360×480 | Half horizontally |
| 4:1:1 | 720×480 | 180×480 | 180×480 | Quarter horizontally |
| 4:2:0 | 720×480 | 360×240 | 360×240 | Half horizontally and vertically |

These are stored sample counts, not the physical pixel dimensions at which the
video must be displayed.

4:1:1 and 4:2:0 contain the same total number of Cb and Cr samples: 86,400
samples per chroma plane in a 720×480 frame. They distribute those samples
differently. The 4:2:0 grid has twice as many chroma columns but half as many
chroma rows; 4:1:1 has full chroma-row density but only one quarter of the luma
column density. Neither has a denser chroma grid overall.

### 4:4:4

Every stored luma position has corresponding Cb and Cr samples. This is the
best working format when repeated filtering, deinterlacing, or scaling will be
performed because those operations do not first need to reconstruct a smaller
chroma grid.

### 4:2:2

Each pair of horizontal luma samples shares one Cb and one Cr sample. Vertical
chroma resolution is unchanged. This is the format used by the lossless FFV1
Hauppauge capture path.

### 4:1:1

Each group of four horizontal luma samples shares one Cb and one Cr sample.
Vertical chroma resolution is unchanged. NTSC DV, including output from the
Sony DCR-TRV330, uses this format.

Compared with 4:2:2, 4:1:1 can make a vertical saturated-colour boundary less
precise because only 180 chroma samples describe the width of a 720-sample
frame. This does not reduce luma to 180 samples; brightness detail still uses
all 720 stored positions.

### 4:2:0

Chroma is stored at half the luma resolution in both directions. This format
is common for DVD, streaming, and broadly compatible H.264 distribution files.
It provides only one quarter as many samples in each chroma plane as 4:4:4,
while retaining the full luma grid.

## Stored pixels versus display pixels

NTSC DV and DVD commonly store 720×480 samples with non-square pixels. A
player normally displays the intended 4:3 image at an equivalent shape such as
640×480 square pixels. It therefore performs spatial resampling in addition to
reconstructing the chroma planes.

Conceptually, for a 640×480 display of a 720×480 source:

- 4:4:4 begins with 720 chroma columns and 480 chroma rows.
- 4:2:2 begins with 360 chroma columns and 480 chroma rows.
- 4:1:1 begins with 180 chroma columns and 480 chroma rows.
- 4:2:0 begins with 360 chroma columns and 240 chroma rows.

The player reconstructs every one of these to the output RGB grid. The monitor
does not reveal the stored chroma grid directly; what the viewer sees is how
accurately that reconstructed colour follows the luma detail.

On natural Hi8 or VHS footage, analog chroma is already comparatively soft, so
the difference can be subtle. It is easier to see on strongly saturated edges,
small coloured lettering, graphics, or chroma-key material. Noise, playback
deck behavior, clipping, tracking, and timing stability can be more visible
than the difference between two chroma formats.

## Interlaced material

An interlaced frame contains two fields captured at different times. Formats
without vertical chroma reduction—4:4:4, 4:2:2, and 4:1:1—retain a chroma row
for every stored luma row. Their chroma still needs correct spatial siting, but
vertical subsampling does not combine pairs of rows.

4:2:0 does reduce chroma vertically. Interlaced 4:2:0 must therefore be handled
as interlaced chroma with field-aware positioning. Treating it as an ordinary
progressive 2×2 grid can mix chroma information from fields captured at
different moments and produce colour artifacts on motion.

## Chroma siting

The sample count does not fully describe a chroma format. The decoder also
needs to know where each chroma sample is positioned relative to luma.

NTSC DV uses top-left-sited 4:1:1 chroma. During conversion, assuming centred
samples would shift the reconstructed colour horizontally relative to luma.
That shift is small, but it is measurable at hard colour boundaries.

A processing stage that converts DV to 4:4:4 should therefore state the input
and output siting explicitly, for example:

```text
zscale=chromalin=topleft:chromal=topleft:filter=lanczos,
format=yuv444p,
bwdif=...
```

The conversion creates a full 4:4:4 working grid with the DV samples in their
proper spatial position before deinterlacing.

## What conversion and upscaling can recover

Converting 4:1:1, 4:2:2, or 4:2:0 to 4:4:4 does not recreate colour detail that
was never stored. It interpolates the existing chroma samples onto a denser
working grid.

That conversion is still important before processing:

- Filters can operate on luma and chroma at matching dimensions.
- Deinterlacing does not trigger an unintended intermediate conversion.
- Repeated encoding stages do not repeatedly discard chroma samples.
- Chroma siting can be corrected once, explicitly.

Likewise, a 2× AI upscale produces more output pixels but cannot establish the
true original colour at positions that were never sampled. An RGB neural
upscaler may generate visually plausible detail, but the denser output should
not be confused with newly measured source information.

For a 2× 1440×960 result displayed as 4:3, all output pixels receive RGB
values. The original DV colour evidence still began as only 180×480 Cb and Cr
samples before reconstruction and enhancement.

## From capture to final copy

### Capture

- DCR-TRV330 FireWire output is NTSC DV 4:1:1.
- Hauppauge lossless FFV1 capture is 4:2:2.
- DVD MPEG-2 material is normally 4:2:0.

The Hauppauge path preserves a denser chroma grid and avoids DV's lossy encode,
but that alone does not prove that it produces the better capture. Tests in
`../Hauppauge610/HAUPPAUGE_CAPTURE_NOTES.md` found that deck behavior, clipping,
and measurement problems prevented a general Hauppauge-versus-TRV330 verdict.

### Processing and upscaling

When a capture is processed further -- filtered, deinterlaced, or upscaled,
by AI or otherwise -- convert DV's 4:1:1 to correctly sited 4:4:4 once, before
deinterlacing, and keep every intermediate at 4:4:4, so that no stage is fed
another subsampled generation. An upscaler works on decoded RGB frames in any
case.

### Final output

A copy to watch and share is normally YUV 4:2:0, H.264, in MP4: 4:2:0 is
applied once, at the end, for broad player and device compatibility. A copy
that will be processed further is better kept at 4:4:4 (for example H.264
4:4:4 at CRF 16, in MKV).

Neither output is mathematically lossless. YUV 4:4:4 avoids chroma subsampling,
while CRF still controls lossy H.264 quantization.

## Practical conclusions

- Chroma subsampling reduces stored colour resolution, not luma resolution.
- A modern display still shows RGB at every output pixel; the player
  reconstructs missing chroma positions.
- Reduced chroma resolution is most visible as imprecise saturated-colour
  edges, not as a proportionally lower-resolution whole picture.
- Converting to 4:4:4 before processing prevents additional loss but does not
  restore measurements absent from the source.
- Preserve 4:4:4 through intermediate processing, then choose 4:2:0 for
  compatibility, or 4:4:4 when further processing justifies it.
- Judge complete capture chains by actual results rather than chroma notation
  alone.
