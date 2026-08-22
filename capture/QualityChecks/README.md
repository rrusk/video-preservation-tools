# Capture quality checks

Tools for judging how well a tape captured. Everything here **measures and
flags**; none of it returns a verdict. A flagged frame means "this is unlike
its neighbours", which is a place to look, not a defect that has been
established. The decision is always made by watching the footage.

## Tools

| Tool | Use |
|---|---|
| [`hi8_quality.sh`](hi8_quality.sh) | Quality report for a Hi8 tape captured as DV: brightness and colour measurements, possible dropouts, differences between the two fields, audio levels, and a brightness histogram. |
| [`vhs_quality.sh`](vhs_quality.sh) | The same report for a VHS tape captured as DV. A normal report also generates an editable `_adjust.sh` correction script beside each input; it does not run that script. `--correction-cmd` adds a separate brightness-correction command to the report. |
| [`luma_bandwidth.py`](luma_bandwidth.py) | Estimate how much fine horizontal brightness detail a tape recorded (its luma bandwidth), to help distinguish Hi8 (~5 MHz) from Video8 (~3 MHz) on an unmarked cassette. |
| [`Dropouts/`](Dropouts/) | Standalone dropout-detection experiments and the frame-level review tools. See [`Dropouts/README.md`](Dropouts/README.md); it is not summarised here. |

Both report tools accept a capture session directory or a video file, and both
support `--sample SECONDS` for an indicative result before committing to a full
run — a two-hour Hi8 tape takes roughly 45–75 minutes to analyse, a 120-second
sample about one minute.

## Terms in the reports

| Term | How to read it |
|---|---|
| Luma / chroma | Brightness / colour information. `Y` denotes luma; `U` and `V` describe colour differences. |
| `signalstats`, `YAVG`, `YMAX`, `YDIF` | FFmpeg's picture measurements: average brightness, maximum brightness, and change from the previous frame. A high YDIF can be ordinary motion or a scene cut. |
| Histogram / clipping / headroom | A histogram counts pixels at each brightness. Clipping cuts values off at a limit; headroom is the room below it. A maximum value alone does not establish widespread clipping or its cause. |
| Inter-field PSNRf | A numerical comparison between the alternating line sets (fields) in an interlaced frame. A sudden change is a place to inspect, not proof of damage. |
| AFM / RMS / dBFS | AFM is Audio Frequency Modulation, used for analog Video8/Hi8 sound. RMS measures average audio level over a window; dBFS expresses level relative to the digital ceiling of 0 dBFS. |
| MHz / dB | Megahertz measures signal frequency; decibels express a ratio. In the bandwidth report, they describe picture detail relative to noise, not file size or audio loudness. |

The [video glossary](../../docs/video-terms.md) explains these and other
format, timing and audio terms. Generated adjustment scripts offer settings
to review, not proof that corrections are needed. `--histogram-only` skips
adjustment-script generation; a normal VHS report regenerates the script at
the same path, replacing any edits made to an older one.

## Why `luma_bandwidth.py` reports a classification

It is the exception to the rule above, and the exception is deliberate. The
question it answers -- which mode was this recorded in -- has two discrete
answers rather than a continuum, so reporting only a number would leave every
caller to apply the same threshold by hand and get it wrong in the same ways.

The classification is still hedged, and the hedges carry the meaning:

- **likely high-band (Hi8 class)** / **likely low-band (Video8 / VHS class)**
  -- the measurement supports that reading.
- **ambiguous** -- the value falls between the thresholds.
- **indeterminate** -- the footage never contained enough fine detail to
  demonstrate bandwidth. This is *not* a quiet vote for Video8, and it is the
  most common wrong answer a naive spectrum reading gives: soft focus, motion
  blur and flat subjects all look exactly like a narrow recording channel.

Point it at the capture rather than at an enhanced or distribution copy. Any
container works and a lossless copy is exact, but lossy compression smooths
away the fine detail the measurement depends on: an H.264 CRF 32 copy of a clip
scoring 6.9 dB fell to 4.2 dB and lost its verdict to "ambiguous".

### Reading the output

By default each clip gets a five-line summary and a batch ends with one line
per clip, sorted by discriminant. `--verbose` adds the per-band spectrum, the
refinement history, the scene power-law fit and the rolloff knees — use it when
a verdict looks wrong and you need to see why. `--json` emits every field.

**Everything is measured against the clip's own noise shelf.** A capture is
expected to settle onto a high-frequency noise plateau once recorded detail is
exhausted — tape grain, capture noise and codec ringing, and nothing of the
picture. That plateau is the shelf, read at 4.6–5.4 MHz, below where a DV
codec stops.

Using each clip's own shelf as the reference helps reduce sensitivity to
differences in tape noise and capture chain: the question becomes "how far
does this clip stand above its own noise" rather than an absolute level. It
reduces that sensitivity rather than removing it — the shelf itself comes from
the tape and the playback path, which is why format and chain remain
confounded in the calibration below.

| field | band | what it means | how to read it |
|---|---|---|---|
| `discriminant` | 3.5–4.5 MHz | Carries the verdict. A ~3 MHz format has only noise here *and* in the shelf, so the difference collapses; a ~5 MHz format still has picture detail here, so it opens up. | ≤ 4.0 dB low-band, ≥ 6.2 dB high-band, between the two ambiguous. Observed 2.1–9.3 dB across the calibration. |
| `detail over shelf` | 2.0–3.0 MHz | The guard against calling a soft clip low-band. Every 8 mm format records this band, so a clip with nothing here has no detail to measure rather than a narrow channel. | Below 9.0 dB the clip is reported **indeterminate**. Calibration clips ran 12.0–20.6 dB, so this rarely fires. |
| `shelf tilt` | 4.6–5.4 MHz | Checks the shelf really is noise. A shelf still falling steeply across its own width means the clip carries detail past it, so the discriminant is an understatement. | Above 4.5 dB raises a warning and the verdict is conservative. Calibration median 3.0 dB, range 0.3–5.8. |
| `strong energy through` | — | Highest frequency still standing 6 dB above the shelf: roughly what the tape demonstrably recorded. | Descriptive only; it does not feed the verdict. ~3 MHz on VHS, ~4.2 MHz on Hi8 here. |
| `rolloff from` | — | Where the spectrum first departs 3 dB from the scene's own fitted power law — the format's rolloff rather than the scene's falloff. | Descriptive only. |
| `refinement` | — | The discriminant at each sampling level, and the residual it settled to. | Converged means the last level moved it by ≤ 0.15 dB. An unsettled clip is flagged and its number should not be trusted. |

The `[INFO]` refinement lines show successive estimates of the same
discriminant as sampling points are added — for example `16 points -> 6.29`,
`32 -> 6.51`, `64 -> 6.69`, `128 -> 6.77 dB`. The last step moved the value by
only 0.08 dB, below the 0.15 dB convergence limit, so sampling stopped at 128
points. A clip that never settles is reported unconverged and its number should
not be relied on.

A worked line: `discriminant 6.77 dB   detail over shelf 18.6 dB   shelf tilt
2.5 dB` reads as — plenty of detail present to measure (18.6, far above 9.0);
the shelf is genuinely noise (2.5, below 4.5); and the diagnostic band stands
6.77 dB above it, past the 6.2 threshold, so high-band.

**Why `strong energy through ~4.2 MHz, rolloff from ~2.5 MHz` is not a
contradiction of a high-band verdict.** Neither figure is a bandwidth endpoint.

- `strong energy through` is not the format's nominal bandwidth. It is simply
  the highest frequency in *this footage* still 6 dB above *this clip's* noise
  shelf, so it depends on how much fine detail the scene happened to contain.
- A ~5 MHz class system is not a brick wall at 5 MHz. Response declines
  gradually and still carries usable information well above the point where
  rolloff begins, so a gentle rolloff starting early is entirely normal.
- `rolloff from` is a scene-relative spectral knee, not a cutoff. It reports
  where the spectrum first departs from the scene's own fitted power law.

There is a floor on that last figure worth knowing: the power law is fitted
over 0.8–2.5 MHz and the knee search begins immediately above the fit band, so
2.5 MHz is the earliest value the algorithm can report. Eight of the 95
calibration clips sit on that floor. Read a result near 2.5 MHz as "rolloff is
already detectable above the fit region", never as "this recording has 2.5 MHz
of bandwidth".

The verdict comes from one number — how far the 3.5–4.5 MHz band stands above
the clip's own high-frequency noise shelf. Calibrated against 98 clips from 84
tapes: 10 known VHS tapes as low-band ground truth, 21 Hi8 tapes, and 53
Digital8 clips as a known high-bandwidth digital control.

| class | tapes | files | discriminant | verdicts at 4.0 / 6.2 dB |
|---|---|---|---|---|
| VHS (ground truth, ~3 MHz) | 10 | 12 | 2.13–6.12 | 8 low-band, 4 ambiguous, 0 wrong |
| Hi8 (~5 MHz) | 21 | 33 | 5.84–7.81 | 24 high-band, 9 ambiguous |
| Digital8 (~5.75 MHz, digital) | 53 | 53 | 3.70–9.30 | 41 high-band, 10 ambiguous, 2 low |

Verdicts name the **band**, not the format, because the measurement cannot
separate Video8 from any other ~3 MHz format — VHS and Betamax read alike.
Which format supplied that channel is your inference, not the tool's.

The classes separate as populations — medians 3.12, 6.79 and 6.83 dB — but
overlap individually, and content drives much of the spread. The three highest
VHS tapes were all high-motion material; two Digital8 clips, the
widest-bandwidth material in the study, read low-band. So a high reading is not
proof of a high-band format, nor a low reading of a low-band one. A
collection's distribution is strong evidence; one tape's number is weak. The
thresholds favour "ambiguous" over a wrong high-band call, since a false
provenance claim is the costlier error.

Two things it has never been tested against: a real Video8 recording and PAL.
VHS substitutes for the low band because both cap luma near 3 MHz — standard 8
mm uses a 4.2–5.4 MHz FM carrier against Hi8's 5.7–7.7 MHz, and that cap comes
from the modulator, not the camera, so even a Hi8 camcorder recording on a
Video8 cassette is held to it.

What stays untested is whether a low-band 8 mm recording's *noise* reads like
VHS here, since the shelf the discriminant is measured against comes from the
tape and playback path. Treat a low-band verdict close to the boundary with
more doubt than one well below it.

Where a collection is being checked for mislabelled tapes, the **shape of the
distribution** is better evidence than any single threshold. A set recorded in
one format tends to be unimodal; tapes recorded in the other should show up as
a separate cluster. That is population-level evidence and it is strong, but it
is not proof: it assumes the other format would land where your controls land,
and if your controls came through a different playback chain than the tapes
under test, that assumption is untested.

The luma sample rate is inferred as 13.5 MHz, which holds for a 720-wide
BT.601 capture. A rescaled file needs `--sample-rate`, or every frequency
reported is wrong by the scaling ratio.

Sampling refines until the result settles, from a golden-ratio sequence rather
than an even grid. Both were forced by measured failures: a fixed count is one
draw and carries its luck (an Hi8 tape gave 5.03–6.82 dB across counts 44–60),
and an even grid aliases against periodic content (a tape with a repeating
structure swung 4.84–6.02 dB between neighbouring counts). Refinement converges to a residual
median of 0.06 dB. `--segments` forces a fixed count and disables both
protections; it exists for diagnosis, not for routine use.

The tool tests the **recording**, not the cassette: it cannot say whether the
stock was Hi8 or MP, only whether the machine was recording in Hi8 mode.

## One capture or two

The distinction matters more than any individual metric.

**One capture** gives a brightness calibration report: signal levels, clipping,
and the luma histogram. It says how the capture chain was set up.

**Two captures of the same tape**, from different camcorders or different
passes, give the paired analysis, and that is the primary diagnostic. Its value
is in coincidence:

- an event present in **both** captures points toward the tape itself;
- an event present in **only one** points toward a head, tracking, or transport
  problem in that machine.

Coincidence is strong evidence, not proof: two captures can share a false
positive from the same scene content, and an intermittent head or tape-contact
problem can appear in one pass and not the next. It remains the best separation
available, and no single-capture metric offers anything like it. If a tape
matters and a second machine is available, capture it twice.

Frame pairing is aligned automatically from audio peaks, or from a
`dual_compare.sh` `alignment.json` passed with `--alignment` (Hi8 only), which
also re-checks the offset at intervals rather than trusting one measurement.

## Measurements, not verdicts

The reports write their raw series beside the capture — `a_stats.log`,
`dropouts_a.txt`, `audio_metrics_a.txt`, `luma_hist_a.txt`, `report.txt`, and
the `_b` equivalents in two-capture mode. Read them as evidence:

- **YDIF dropout flags** mark frames differing sharply from their predecessor.
  Scene cuts, fast motion, and tape noise all do that too.
- **VREP** (vertical repetition) measures how much each line resembles the one
  above it. High VREP suggests smeared or repeated lines from a head clog or
  poor tape contact — and also occurs in genuinely flat footage.
- **Brightness and clipping figures** describe the capture chain, not the tape.
- **PSNRf** is described below.

Use the [dropout guide](Dropouts/README.md) to inspect candidates and decide
which need attention. Automated signals alone cannot reliably distinguish
damage from ordinary footage.

### Mark chapters while reviewing

Dropout candidates are not chapter boundaries. Mark chapters by hand with
`dv/dv_annotate.sh` while reviewing the footage; this avoids filling a chapter
list with false-positive detection events.

## PSNRf and its threshold

PSNRf is the peak signal-to-noise ratio between the odd and even fields of one
interlaced frame. Fields of a cleanly captured frame are highly similar and
PSNRf sits high — typically 40–60 dB on clean Hi8. A head clog, a TBC
line-repeat, or partial tape contact makes the fields diverge and PSNRf drops
sharply at that frame.

Frames below the threshold are written to `psnrf_a.log` and `psnrf_b.log` in the
report directory, each with a timestamp derived from the frame number and the
source frame rate, so they can be pasted straight into `mpv` to seek to the
frame in question.

**The 30 dB threshold is uncalibrated.** It was a starting value, not a measured
one, and neither it nor the "higher is better" direction has been checked
against real Hi8 captures with known damage. A dip therefore means *these frames
differ between fields more than most*, not *this is damage*. Calibration is
parked until representative captures — clean tape, known dropouts, known
tracking problems, ideally a head-clog episode — can be labelled and checked for
actual separation. A fixed threshold may not even be the right shape; a
percentile of each file's own distribution might travel better between tapes.

What the functional tests do establish, and what therefore needs no rework: the
implemented analysis produces low PSNRf values over a synthetic differing-field
fixture, records those frames with advancing seekable timestamps, and degrades
to `N/A` when the analysis is unavailable. That is a statement about the
implementation against a synthetic fixture — it is not evidence that PSNRf
identifies real tape damage, which is the open question above.
