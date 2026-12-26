#!/usr/bin/env python3
"""
detect_dropouts.py - Detect dropout events in DV and MKV video files using
                     per-frame signalstats metrics (YAVG and YDIF).

Supports both raw DV captures (.dv) and derived MKV files produced by an
enhancement pipeline (enhanced/ subdirectory).  Frame rate is probed
automatically via ffprobe, so 29.97 fps DV and 60 fps MKV files are both
handled correctly.  Upscaling tends to amplify glitches, making them
easier to spot in the derived files.

Derived MKV files are de-interlaced to ~59.94 fps by field separation
(each interlaced field becomes one progressive frame).  Consecutive frames
are therefore field-pairs from the same original interlaced frame and are
nearly identical, so natural-motion YDIF values are roughly half those seen
at 29.97 fps.  Scale the YDIF threshold accordingly:

    DV source (29.97 fps):          --ydif-threshold 40  (default)
    Derived MKV (59.94 fps):        --ydif-threshold 20

YAVG blank/flash thresholds are unaffected by frame rate or enhancement
processing and need no adjustment.  Frame-interpolated MKV files (a small
subset, each superseded by a non-interpolated re-encode) have synthesised
inter-frame motion and are not the intended target for this script.

Two complementary detection modes run in a single ffmpeg pass:

  YAVG mode — detects multi-frame signal loss events:
    Flash frames:  YAVG > flash_threshold  (FM carrier overload)
    Blank frames:  YAVG < blank_threshold  (TRV330 blue mute / signal loss)
    Event types:
      flash+blank — flash followed by sub-threshold blank (classic dropout)
      blank       — sub-threshold blank without a preceding flash
    Flash-only events (no blank) are suppressed as scene content.
    Sustained bright content (sky, beach) is suppressed via max_flash_frames.

  YDIF mode — detects single-frame glitches and multi-frame corruption:
    YDIF measures mean absolute luma difference between adjacent frames.

    Spike (single corrupt frame): produces exactly TWO consecutive high-YDIF
      frames. A scene cut produces only ONE, suppressing false positives.

    Corrupt (multi-frame DV error concealment): a run of 4+ consecutive
      high-YDIF frames. DV codec error concealment produces visually obvious
      corruption (pixel blocks, colour streaking, noise) whose mean luma
      (YAVG) stays in the normal scene range, making it invisible to the
      YAVG detector. The sustained YDIF run identifies these events. A run is
      only reported if it passes a peak-YDIF (>=60) or YAVG-stdev (>=10)
      guard, which suppresses moderate sustained motion (e.g. a pan) that
      clears the threshold but is not corruption.

  Row-band mode (opt-in via --rows N; OFF by default) — spatially-local
    defects: frame-mean metrics average away a horizontal dropout streak
    occupying part of the frame height (classic Hi8 head-clog/oxide defect).
    This mode slices each frame into N bands and flags the hot band only when
    it both exceeds the other bands (spatial gate, rejects full-frame flashes)
    AND spikes above its own recent history (temporal gate, rejects sustained
    motion). Adds a separate decode pass. Use --row-dump to inspect raw
    per-band values (with baseline and jump ratio) when re-tuning.

  Field-disparity mode (opt-in via --field-bands N; OFF by default) -- the
    signature of a tape-track defect: on a helical-scan tape each field is one
    head pass over one diagonal track, so a crease, shed oxide or a momentary
    head clog damages a run of lines in ONE field while the other field of the
    same frame is intact. This mode measures, per horizontal band, the mean
    absolute difference between the even and odd lines within each frame. A
    band whose two fields suddenly disagree far more than they did a moment
    ago -- and more than the rest of the frame -- is a candidate. The
    decisive test is which field changed: each field is also compared with
    its own previous copy, and the damaged field must have changed several
    times more than the other. Motion, a pan across fine texture and a whip
    change both fields alike and are rejected; a head-pass defect changes one.
    The event names that field. Runs in its own decode pass. --field-dump
    prints the per-band values with baseline, jump and asymmetry for re-tuning.

  Line mode (opt-in via --lines; OFF by default; needs numpy) -- the same
    single-field signature judged per scan-line pair, because most recorded
    dropouts on these tapes are one or two lines, which a band mean over 24
    line pairs dilutes below any floor. Each line pair's intra-frame
    disparity is compared with the frame's median line disparity, and with
    the same line's median over the previous half second (a standing edge
    under hand-held shake is combed in every frame, a dropout in one); for
    4:1:1 and 4:2:2 sources the chroma disparity is compared with its own
    median, where a coloured hairline stands out when its luma barely does.
    The damaged field must have changed against the previous frame several
    times more than the other, must change again against the next (a cut
    that falls between two fields leaves its new field standing), and the
    damaged line must not be found one or two line pairs over in the
    adjacent frames (an edge drifting down the picture is; a dropout is
    not). A frame whose median line disparity is itself far above normal
    is judged whole -- a lost head pass. Events name the field and the rows.

Threshold rationale (calibrated against TRV330 Hi8 captures at 29.97 fps):
    Flash threshold (140): FM carrier overload — analog signal briefly
        exceeds normal luma range before collapsing. Normal content < 130.
    Blank threshold (50):  TRV330 blue mute frames have YAVG~81. Genuine
        signal loss dips well below 81. Dark scenes stay 60-70 and are
        excluded. 50 cleanly separates signal loss from dark content.
    YDIF spike threshold (40): Normal motion produces YDIF 5-15. Single-
        frame glitches produce YDIF 40-50 on both the arrival and return
        frames. 40 gives good margin above normal content while staying
        below typical glitch values of 46+.
    YDIF run min frames (4): A sustained run of this many or more consecutive
        high-YDIF frames is reported as a "corrupt" event (DV error
        concealment).  Must be > 2 to avoid overlap with spike detection.
        At 29.97fps, 4 frames = ~0.13s.  Adjustable via --ydif-run-min-frames.
    YDIF at 59.94 fps (20): De-interlaced field-pairs are nearly identical,
        so natural-motion YDIF is ~half the 29.97 fps value.  Glitch YDIF
        scales proportionally: 40 × (29.97 / 59.94) ≈ 20.  Use
        --ydif-threshold 20 when scanning derived MKV files.

Cluster-aware view script generation:
    When many events fall close together (e.g. a section of badly degraded
    tape producing dozens of short blank events), generating one 20-second
    clip per event results in heavily overlapping, redundant playback.
    Instead, events within --cluster-window seconds of each other are
    grouped into a single viewing clip that spans all of them, with
    --view-lead-in seconds of context before the first event and
    --view-lead-out seconds after the last.  Isolated events get their
    own clip as before (centred on the mid-point of the event).

Usage:
    detect_dropouts.py [options] <input.dv|input.mkv>

    DV source:      detect_dropouts.py input.dv
    Derived MKV:    detect_dropouts.py --ydif-threshold 20 input.mkv

Options:
    -f, --flash-threshold FLOAT   YAVG flash threshold (default: 140)
    -b, --blank-threshold FLOAT   YAVG blank threshold (default: 50)
    -m, --min-event-frames INT    Min consecutive anomalous frames for
                                  YAVG events (default: 3)
    -g, --merge-gap INT           Merge YAVG events separated by <= this
                                  many frames (default: 5)
    --max-flash-frames INT        Max frames above flash_threshold in a YAVG
                                  event before the flash component is ignored
                                  and the event is reclassified as blank.
                                  Prevents sustained bright content (sunny
                                  beach, sky) from being labelled flash+blank.
                                  (default: 10, ~0.33s at 29.97fps)
    --flash-drop-margin FLOAT     For flash events without a sub-threshold
                                  blank, the post-flash mean YAVG must be at
                                  least this many units below the pre-flash
                                  mean YAVG to be reported as a dropout.
                                  Suppresses scene lighting flashes that
                                  return to the pre-flash level. (default: 10)
    -y, --ydif-threshold FLOAT    YDIF spike threshold (default: 40)
    --ydif-run-peak-min FLOAT     Corrupt-run guard: min peak YDIF in the run
                                  (suppresses motion FPs) (default: 60)
    --ydif-run-yavg-stdev-min FLOAT
                                  Corrupt-run guard: min YAVG stdev in the run
                                  (default: 10)
    --rows INT                    Enable row-band spatial detector with this
                                  many bands (0 = off; OFF by default). Adds a
                                  decode pass. (default: 0)
    --row-crop-bottom INT         Lines excluded from frame bottom before
                                  banding (head-switch noise) (default: 8)
    --row-ratio FLOAT             Spatial gate: hot band YDIF >= this x median
                                  of other bands (default: 2.5)
    --row-floor FLOAT             Hot band YDIF must be at least this (default: 30)
    --row-jump FLOAT              Temporal gate: hot band YDIF >= this x its own
                                  trailing-median baseline (default: 2.5)
    --row-baseline-win INT        Trailing frames for the temporal baseline
                                  (default: 15)
    --row-return-frac FLOAT       After a run, hot band must fall below this
                                  fraction of run peak, else rejected as
                                  sustained motion (default: 0.5)
    --row-spatial                 Add a sobel edge-energy pass (second decode);
                                  require the hot band's edge energy to spike
                                  too (blocky corruption vs smooth motion)
    --row-spatial-jump FLOAT      Edge energy >= this x its own trailing-median
                                  baseline (default: 1.5)
    --row-min-frames INT          Min consecutive flagged frames (default: 1)
    --row-dump                    Diagnostic: print per-frame per-band YDIF
                                  table (with baseline + jump; add --row-spatial
                                  for edge-energy columns) and exit
    --field-bands INT             Enable field-disparity detector with this
                                  many bands (default: 0 = off); flags a band
                                  whose even and odd lines suddenly disagree
    --field-floor FLOAT           Hot band disparity must be >= this (default: 30)
    --field-ratio FLOAT           Hot band >= this x median of other bands
                                  (default: 2.5)
    --field-jump FLOAT            Hot band >= this x its trailing median, and the
                                  run peak >= this x its shoulders (default: 3)
    --field-baseline-win INT      Trailing-median window, frames (default: 15)
    --field-return-frac FLOAT     After the run the band must fall below this x
                                  the peak (default: 0.5)
    --field-min-frames INT        Minimum run length (default: 1)
    --field-asym FLOAT            Damaged field's change from its previous copy
                                  must be this x the other field's (default: 3)
    --field-dump                  Print per-band disparity values and exit
    --lines                       Enable the per-scan-line detector (numpy)
    --line-jump FLOAT             Luma line disparity >= this x the frame's line
                                  median (default: 4)
    --line-floor FLOAT            and at least this (default: 10)
    --line-chroma-jump FLOAT      or chroma line disparity >= this x its median,
                                  luma still >= 2x its median (default: 8)
    --line-chroma-floor FLOAT     and at least this (default: 4)
    --line-tjump FLOAT            and >= this x the same line's median over the
                                  previous --line-twin frames (default: 3, 15)
    --line-asym FLOAT             one field's change vs the previous frame >= this
                                  x the other's (default: 3.5)
    --line-persist FLOAT          the damaged field must change again vs the next
                                  frame by this x (default: 0.5; 0 disables)
    --line-motion FLOAT           the damaged line's best match one or two line
                                  pairs over in the adjacent frames must still
                                  differ by this x its change (default: 0.5)
    --line-whole-floor FLOAT      a frame whose median line disparity reaches this
                                  is judged whole (default: 30)
    --line-max-lines INT          more damaged line pairs than this is not a line
                                  event (default: 180)
    --no-ydif                     Disable YDIF spike detection
    --no-yavg                     Disable YAVG blank/flash detection
    -s, --start-time STR          Seek to timestamp (e.g. 00:00:00)
    -d, --duration STR            Duration to scan (e.g. 00:45:00)
    -e, --end-time STR            Scan until timestamp (e.g. 00:45:00);
                                  mutually exclusive with --duration
    -v, --verbose                 Print per-frame values for each event
    --no-view-script              Suppress view script generation
    --view-script-dir DIR         Directory for view script (default: input file dir)
    --force-view-script           Replace an existing generated view script
    --view-dropout-script PATH    Path to view_dropout.sh (default: same dir as script)
    --cluster-window FLOAT        Cluster events within this many seconds into
                                  a single viewing clip (default: 30.0)
    --view-lead-in FLOAT          Seconds of context before first event in a clip
                                  (default: 10.0)
    --view-lead-out FLOAT         Seconds of context after last event in a clip
                                  (default: 10.0)
    --series DIR                  Write every per-frame series the passes
                                  computed to DIR as gzipped TSV: what each
                                  moment measured, not only the moments a
                                  pass objected to. Each row carries the
                                  frame of the file it is and its time, so a
                                  later question is answered against the
                                  tape rather than against a row number
    --audio                       Measure the audio too (level, dynamics,
                                  clipping, channel balance, spectral shape,
                                  mutes), per window of samples with the
                                  time each covers; needs --series
    --ffmpeg PATH                 ffmpeg for the audio pass: aspectralstats
                                  needs a build newer than 4.4 and is done
                                  without if absent (default: ffmpeg)

Output files (written alongside input file by default):
    <stem>_view_events.sh  — executable shell script with one view_dropout.sh
                             call per event or cluster, each annotated with
                             event type and what to look for.  Run it to step
                             through all events sequentially; quit each clip
                             with q to advance.
"""

import argparse
import collections
import json
import math
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import re

__version__ = "1.0.0"
HERE_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
FLASH_THRESHOLD_DEFAULT = 140.0
BLANK_THRESHOLD_DEFAULT = 50.0
MIN_EVENT_FRAMES_DEFAULT = 3
MERGE_GAP_DEFAULT = 5
YDIF_THRESHOLD_DEFAULT = 40.0
YAVG_DEV_MIN_DEFAULT = 20.0  # min YAVG deviation from neighbours for a spike

# A genuine FM carrier flash lasts at most a few frames before signal
# collapse.  More than this many consecutive above-threshold frames means
# sustained bright content (sky, beach), not a flash.  At 29.97fps, 10
# frames = ~0.33s; at 59.94fps scale proportionally if needed.
MAX_FLASH_FRAMES_DEFAULT = 10

# Sustained-YDIF corruption detector: a run of consecutive frames all with
# YDIF >= ydif_threshold, longer than a spike (one or two bad frames: 2 or 3
# high-YDIF frames).  DV codec error concealment produces multi-
# frame corruption visible as pixel blocks/noise that the YAVG detector
# misses because the mean luma stays in the normal range.
# Minimum run length to distinguish from spike events and camera motion bursts.
YDIF_RUN_MIN_FRAMES_DEFAULT = 4
# A camera pan or fast motion can sustain YDIF just above the threshold with
# stable YAVG. Two guards distinguish genuine corruption from motion; either
# passing is sufficient to report the event:
#   Peak YDIF: genuine corruption drives YDIF well above threshold; camera
#              motion at 29.97fps rarely exceeds 60 (observed motion FP peaked
#              at 49.5; real corruption peaked at 87.7).
#   YAVG stdev: corruption causes erratic luma swings (e.g. alternating
#              interlaced fields, stdev ~29); smooth motion keeps YAVG stable
#              (stdev ~1.5).
YDIF_RUN_PEAK_MIN_DEFAULT = 60.0        # min peak YDIF within the run
YDIF_RUN_YAVG_STDEV_MIN_DEFAULT = 10.0  # min YAVG stdev within the run

# Row-band spatial detector (opt-in via --rows; OFF by default).  Every
# signalstats metric is a whole-frame reduction, so a spatially-local defect
# -- the classic Hi8 horizontal dropout streak occupying a fraction of the
# frame height -- is averaged away and invisible to the frame-mean detectors.
# The row-band detector slices each frame into N horizontal bands, measures
# YDIF per band, and flags a frame using TWO complementary gates on the
# hottest band, because either gate alone misfires on busy footage:
#
#   spatial gate  -- hot band YDIF >= ROW_RATIO x median of the OTHER bands in
#                    the same frame.  Rejects full-frame flashes (every band
#                    jumps together, so the ratio stays near 1).
#   temporal gate -- hot band YDIF >= ROW_JUMP x its OWN trailing-median
#                    baseline over the previous ROW_BASELINE_WIN frames.
#                    Rejects sustained camera motion / foliage: a band that
#                    has been busy for a while has a high baseline, so a
#                    steady-state level is not a "jump"; only a sharp spike
#                    above the band's own recent history passes.
#
# A genuine horizontal dropout is both spatially local (one band) AND a sharp
# temporal transient (sudden onset/offset), so it clears both gates, while the
# two dominant false-positive classes -- whole-frame flashes and sustained
# motion -- each fail one.  An absolute floor (ROW_FLOOR) suppresses quiet
# scenes before either ratio is considered.
#
# Calibrated against a confirmed subtle defect on a two-hour Hi8 tape at
# 00:28:05 (top-band streak, frame-mean YDIF ~20, well under the spike
# threshold).  The spatial-only predecessor produced ~400 motion false
# positives per 2-hour tape at floor 35 / ratio 2.5; the temporal gate is what
# separates the real transient from busy-scene motion.  Use --row-dump to
# inspect raw per-band values (now including baseline and jump ratio) when
# re-tuning.
ROW_BANDS_DEFAULT = 0           # 0 = row-band detector disabled
ROW_CROP_BOTTOM_DEFAULT = 8     # exclude bottom N lines (head-switching noise)
ROW_RATIO_DEFAULT = 2.5         # spatial gate: hot band YDIF >= this x median
                                # of other bands (rejects full-frame flashes)
ROW_FLOOR_DEFAULT = 30.0        # and hot band YDIF must be at least this
ROW_JUMP_DEFAULT = 2.5          # temporal gate: hot band YDIF >= this x its own
                                # trailing-median baseline (rejects sustained
                                # motion, which raises a band's baseline too)
ROW_BASELINE_WIN_DEFAULT = 15   # trailing frames for the temporal baseline
                                # (~0.5 s at 29.97 fps)
ROW_RETURN_FRAC_DEFAULT = 0.5   # after a run, the band must fall below this
                                # fraction of the run peak (else it is sustained
                                # motion, not a transient dropout)
ROW_SPATIAL_DEFAULT = False     # enable the sobel edge-energy pass + gate
ROW_SPATIAL_JUMP_DEFAULT = 1.5  # hot band edge energy must spike >= this x its
                                # own trailing-median baseline (blocky vs smooth)
# The sobel pass must reformat to limited-range yuv420p for ffmpeg 4.4's
# signalstats (see run_sobel_bands); that maps full-range edge energy G to
# 16 + (219/255)*G.  Invert it: G = (YAVG - 16) * 255/219.
SOBEL_RANGE_OFFSET = 16.0
SOBEL_RANGE_SCALE = 255.0 / 219.0
ROW_MIN_FRAMES_DEFAULT = 1      # min consecutive flagged frames to report

# Field-disparity detector: mean |even line - odd line| per horizontal band,
# within each frame. A tape-track dropout is confined to one field, so the two
# fields of the damaged band disagree sharply for the duration of the defect
# and agree again afterwards; motion separates the fields too, but smoothly
# and persistently. The same three gates as the row-band detector apply --
# absolute floor, spatial ratio against the other bands, temporal jump against
# the band's own trailing median -- plus the after-return test.
#
# Calibrated on that tape at 00:27:58.577 (even rows 0-104 of one
# frame damaged): the band's disparity was 106.7 against 18.5 the frame
# before and 11.5 after, with the rest of the frame at 8-22, and the even
# field changed by 104 against its previous copy while the odd changed by 26.
# On the same tape a fast head turn, a running child, a slow pan over gravel
# and a whip past a chair all produced sharp one-band disparity of 36-57 --
# and changed both fields alike (ratios 1.0-1.8). The asymmetry gate is what
# separates a head-pass defect from everything the picture itself can do.
FIELD_BANDS_DEFAULT = 0         # 0 = field-disparity detector disabled
FIELD_RATIO_DEFAULT = 2.5       # spatial gate: hot band >= this x median of others
FIELD_FLOOR_DEFAULT = 30.0      # and the hot band's disparity must be at least this
FIELD_JUMP_DEFAULT = 3.0        # temporal gate: hot band >= this x its trailing median
FIELD_BASELINE_WIN_DEFAULT = 15 # trailing-median window, frames (~0.5 s)
FIELD_RETURN_FRAC_DEFAULT = 0.5 # after the run, band must fall below this x peak
FIELD_MIN_FRAMES_DEFAULT = 1    # a one-frame defect is the common case
FIELD_ASYM_DEFAULT = 3.0        # damaged field's change vs its own history must be
                                # this x the other field's: one head pass, not motion

# Line detector: the same single-field signature judged per scan-line pair,
# because most dropouts on these tapes are one or two lines, which a band mean
# over 24 line pairs dilutes below any floor. Each line pair's intra-frame
# disparity is compared with the frame's median line disparity (its own
# baseline: about 3 in luma on quiet footage) and, for 4:1:1 and 4:2:2
# sources whose chroma keeps full vertical resolution, the chroma disparity
# with its median (near 0, so a dropout line's colour streak stands out even
# when its luma barely does). The damaged field must have changed several
# times more than the other against the previous frame.
#
# Calibrated on the eight human-recorded glitches in the collection's
# glitches.tsv files that lie on the DV: single lines with luma disparity
# 12-68 against medians of 3-5, chroma 9 against 0.1-0.3, asymmetry 4-11;
# the two marks at motion measured asymmetry 1.1-1.4.
LINE_JUMP_DEFAULT = 4.0         # luma line disparity >= this x the frame's line median
LINE_FLOOR_DEFAULT = 10.0       # and at least this
LINE_CHROMA_JUMP_DEFAULT = 8.0  # or chroma line disparity >= this x its median, with luma
                                # still at least 2x its median (head-switch and VBI fringe
                                # lines carry chroma noise over luma at the median)
LINE_CHROMA_FLOOR_DEFAULT = 4.0 # and at least this
LINE_ASYM_DEFAULT = 3.5         # one field's change vs the previous frame >= this x the
                                # other's (recorded glitches: 4.2-15; a moving edge: 3.4)
LINE_PERSIST_DEFAULT = 0.5      # the damaged field must change again by at least this x
                                # against the NEXT frame: a dropout is gone by then, the
                                # new field of a cut between fields stays
LINE_MAX_LINES_DEFAULT = 180    # more damaged line pairs than this (of 236) is a
                                # whole-frame event, judged by the rule below instead
LINE_TJUMP_DEFAULT = 3.0        # and the line's disparity >= this x the same line's median
                                # over the previous LINE_TWIN frames: a standing edge under
                                # handheld shake (a horizon) is combed in every frame of the
                                # shot, a dropout in one (recorded glitches: 4.9-13.7x, the
                                # horizon lines 1.1-2.0x)
LINE_TWIN_DEFAULT = 15          # frames of that trailing window (~0.5 s)
LINE_MOTION_DEFAULT = 0.5       # the damaged line must NOT be found, within two line pairs
                                # of its row, in the same field of the previous or next
                                # frame: its best such match must still differ by at least
                                # this x the change that flagged it. An edge drifting down
                                # the picture lands on a fresh line pair every frame and
                                # passes every other gate; it is a real edge that was one
                                # line over a frame earlier. A dropout matches nothing.
LINE_RELAXED_JUMP_DEFAULT = 3.5 # a line short of LINE_JUMP or LINE_ASYM is still damaged at these
LINE_RELAXED_ASYM_DEFAULT = 3.0 # lower limits when it is isolated: unlike the lines two above and
LINE_ISOLATION_DEFAULT = 0.3    # below in its own field, which agree with each other, over this
                                # share of the columns where it stands out from the other field.
                                # A faint dropout line is a line on its own; combing under motion
                                # shifts the whole field, so its own field's neighbours agree with
                                # it (two lines the reviewer saw: 0.39 and 0.33; combing and
                                # motion: 0.29 and below). 0 disables the relaxed limits
TORN_TILES_DEFAULT = 10         # a frame with this many 16x88 tiles torn is a torn frame: part of
TORN_JUMP = 3.0                 # the picture turned to noise. A tile is torn where its lines are
TORN_LEVEL = 10.0               # this many times rougher (each line against the lines two above and
TORN_REACH = 3                  # below in its own field) than the cleanest of the TORN_REACH frames
                                # before AND the cleanest of those after, and by TORN_LEVEL levels:
                                # a torn frame is unlike both sides, a new shot matches the frames
                                # after it. The line rule leaves a frame garbled in both fields,
                                # or in a patch, to the whole-frame rules, whose frame averages
                                # barely move for a patch. 0 disables
SHIFT_SEARCH = 8                # pixels either way the per-band horizontal displacement is
                                # searched over, band against the same band of the frame before:
                                # a time-base error moves lines sideways without disturbing the
                                # field disparity every other rule measures, and shows as one
                                # band disagreeing with the rest of its own frame. Recorded in
                                # the series only -- no rule reads it yet
LINE_WHOLE_FLOOR_DEFAULT = 30.0 # a frame whose MEDIAN line disparity reaches this, with
                                # one field changed against the previous frame and the
                                # other not, is a whole-frame single-field event: a whole
                                # head pass lost. No line stands out from such a frame's
                                # median, so the per-line rule cannot see it.

# Fallback FPS used only if ffprobe fails; overridden per-file by probe_fps().
FPS_FALLBACK = 29.97

# View-script clustering / clip defaults
CLUSTER_WINDOW_DEFAULT = 30.0   # seconds: events closer than this are grouped
VIEW_LEAD_IN_DEFAULT = 10.0     # seconds of context before first event in clip
VIEW_LEAD_OUT_DEFAULT = 10.0    # seconds of context after last event in clip


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def positive_seconds(text: str) -> float:
    """An argparse type: a finite number of seconds greater than zero."""
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"not a number of seconds: {text!r}") from None
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError(f"must be a finite number of seconds above 0, not {text!r}")
    return value


def parse_seek_seconds(s: str) -> float:
    """Parse HH:MM:SS, MM:SS, or plain seconds string to float seconds."""
    parts = s.split(":")
    if len(parts) == 3:
        return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
    elif len(parts) == 2:
        return int(parts[0]) * 60 + float(parts[1])
    return float(s)


def probe_fps(input_file: str) -> float:
    """
    Probe the frame rate of input_file via ffprobe.

    Parses the avg_frame_rate fraction (e.g. "60000/1001" → 59.94,
    "30000/1001" → 29.97) from the first video stream, or for DV its
    r_frame_rate: FFmpeg reports a raw DV stream's avg_frame_rate as its
    1/60000 time base, and DV runs at a constant rate, which r_frame_rate
    gives.  Falls back to FPS_FALLBACK if ffprobe is unavailable or the
    stream has no fps.
    """
    cmd = [
        "ffprobe", "-v", "error",
        "-select_streams", "v:0",
        "-show_entries", "stream=codec_name,r_frame_rate,avg_frame_rate",
        "-of", "default=noprint_wrappers=1",
        input_file,
    ]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        fields = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        key = "r_frame_rate" if fields.get("codec_name") == "dvvideo" else "avg_frame_rate"
        raw = fields.get(key, "").strip()
        if "/" in raw:
            num, den = raw.split("/")
            if int(den) != 0:
                return float(num) / float(den)
        elif raw:
            return float(raw)
    except Exception:
        pass
    print(f"WARNING: could not probe FPS from {input_file}; "
          f"using fallback {FPS_FALLBACK}", file=sys.stderr)
    return FPS_FALLBACK


def abs_timestamp(seek_offset: float, frame_index: int, fps: float) -> str:
    """Return HH:MM:SS.mmm absolute timestamp for a frame at the given fps."""
    total_seconds = seek_offset + frame_index / fps
    h = int(total_seconds // 3600)
    m = int((total_seconds % 3600) // 60)
    s = total_seconds % 60
    return f"{h:02d}:{m:02d}:{s:06.3f}"


# ---------------------------------------------------------------------------
# Data collection
# ---------------------------------------------------------------------------
class PassFailed(RuntimeError):
    """An ffmpeg pass that failed or stopped short. Its figures would leave
    out the frames it never read, or put every later frame's events in the
    wrong place, so the scan stops rather than writing a record from them."""


def expected_frames(input_file: str, start_time: str | None, duration: str | None, fps: float) -> int | None:
    """The frames a pass over the whole of a raw DV stream must read: every
    one the file holds, which its size gives. None for part of a file, or for
    anything but raw DV, whose count is not known without decoding it. A raw
    DV stream whose size is not a whole number of frames has lost the end of
    its last frame, and raises PassFailed: ffmpeg decodes what is left of it
    as a frame, and the count would pass."""
    if start_time or duration:
        return None
    frame_bytes = raw_dv_standard_bytes(input_file, fps)
    if not frame_bytes:
        return None
    size = os.path.getsize(input_file)
    if size % frame_bytes:
        raise PassFailed(f"{input_file} is raw DV but {size} bytes is not a whole number of "
                         f"{frame_bytes}-byte frames: the last frame is cut off")
    return size // frame_bytes


# The frames one pass reads, when main() can tell: every pass of a scan reads
# the same span, so each progress line can say how far through it is.
PROGRESS_TOTAL_FRAMES: int | None = None


def report_progress(frames: int, fps: float, seek_offset: float, note: str = "") -> None:
    """One progress line on stderr: frames read, the position reached in the
    file and, where the span is known, how far through the pass that is.
    Flushed, so a caller reading stderr through a pipe sees it as it comes."""
    pos = seek_offset + frames / fps
    done = f"  {100 * frames / PROGRESS_TOTAL_FRAMES:3.0f}%" if PROGRESS_TOTAL_FRAMES else ""
    print(f"  [{frames:6d} frames]  position ~{int(pos // 3600):02d}:{int(pos % 3600 // 60):02d}:"
          f"{pos % 60:04.1f}{done}{note}", file=sys.stderr, flush=True)


def check_pass(what: str, returncode: int, frames: int, expected: int | None, errors=None) -> None:
    """Raise PassFailed unless ffmpeg exited 0 and, where the count is known,
    the pass read every frame. `errors` is the file ffmpeg's messages went to."""
    tail = ""
    if errors is not None:
        errors.seek(0)
        tail = errors.read().decode("utf-8", "replace").strip()[-2000:]
    if returncode != 0:
        raise PassFailed(f"{what}: ffmpeg exited with status {returncode}" + (f":\n{tail}" if tail else ""))
    if expected is not None and frames != expected:
        raise PassFailed(f"{what}: read {frames} of the {expected} frames the file holds"
                         + (f":\n{tail}" if tail else ""))


def run_signalstats(input_file: str,
                    start_time: str | None,
                    duration: str | None,
                    fps: float,
                    seek_offset: float = 0.0,
                    progress_interval: int = 1800,
                    pts_out: list[float] | None = None) -> tuple[list[float], list[float]]:
    """
    Run ffmpeg signalstats on input_file in a single pass.

    Returns (yavg_values, ydif_values) as parallel lists indexed by frame.

    signalstats emits YAVG and YDIF (and others) for each frame via
    metadata=print:file=-.  Both metrics are collected from the same stream
    so there is no extra decode cost for the dual-mode detection.

    YDIF for the first frame is always 0 (no previous frame to compare).

    Progress is printed to stderr every progress_interval frames.

    Raises PassFailed if ffmpeg fails, or if a pass over a whole raw DV file
    does not read every frame in it.
    """
    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start_time:
        cmd += ["-ss", start_time]
    # Video only: with the audio also routed to the null muxer, -t lets the
    # video run past the limit while the audio catches up. With pts_out the
    # original timestamps are kept (-copyts) and each frame's pts_time is
    # appended, so a caller can locate a moment by time rather than by count
    # -- a seek into an MPEG-PS can land a few frames from the target. Under
    # -copyts, -t would measure against the absolute clock, so the read is
    # bounded by frame count instead.
    if pts_out is not None:
        cmd += ["-copyts"]
    cmd += ["-i", input_file]
    if duration:
        if pts_out is not None:
            cmd += ["-frames:v", str(int(float(duration) * fps) + 2)]
        else:
            cmd += ["-t", duration]
    cmd += [
        "-an", "-vf", "signalstats,metadata=print:file=-",
        "-f", "null", "-"
    ]

    yavg_values: list[float] = []
    ydif_values: list[float] = []
    # Per-frame accumulator: signalstats emits multiple metadata lines per
    # frame; we collect YAVG and YDIF then append when we see the next frame
    # boundary (a new "frame:" line in stderr, or end of stream).
    # Since metadata goes to stdout and ffmpeg progress to stderr, and we
    # discard stderr, we detect frame boundaries by tracking when YAVG
    # appears (one per frame) and using it as the synchronisation point.
    # YDIF appears on a separate line within the same frame block.
    pending_yavg: float | None = None
    pending_ydif: float | None = None
    pending_pts: float = float("nan")
    seen_pts: float = float("nan")
    last_progress = 0

    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errors, text=True)
    try:
        for line in proc.stdout:
            m_yavg = re.search(r"lavfi\.signalstats\.YAVG=([0-9.]+)", line)
            m_ydif = re.search(r"lavfi\.signalstats\.YDIF=([0-9.]+)", line)
            if pts_out is not None:
                m_pts = re.search(r"pts_time:(-?[0-9.]+)", line)
                if m_pts:
                    seen_pts = float(m_pts.group(1))   # header of the frame whose YAVG follows

            if m_yavg:
                # Flush any previously accumulated frame
                if pending_yavg is not None:
                    yavg_values.append(pending_yavg)
                    # YDIF may be missing for the very first frame
                    ydif_values.append(pending_ydif if pending_ydif is not None else 0.0)
                    if pts_out is not None:
                        pts_out.append(pending_pts)
                pending_yavg = float(m_yavg.group(1))
                pending_ydif = None  # reset; YDIF line follows
                pending_pts = seen_pts

            elif m_ydif:
                pending_ydif = float(m_ydif.group(1))

            # Progress reporting keyed on frame count
            frame_count = len(yavg_values)
            if frame_count - last_progress >= progress_interval:
                report_progress(frame_count, fps, seek_offset)
                last_progress = frame_count

        # Flush final frame
        if pending_yavg is not None:
            yavg_values.append(pending_yavg)
            ydif_values.append(pending_ydif if pending_ydif is not None else 0.0)
            if pts_out is not None:
                pts_out.append(pending_pts)

    finally:
        proc.stdout.close()
        proc.wait()
    with errors:
        check_pass("signalstats pass", proc.returncode, len(yavg_values),
                   expected_frames(input_file, start_time, duration, fps), errors)
    return yavg_values, ydif_values


# ---------------------------------------------------------------------------
# YAVG event detection
# ---------------------------------------------------------------------------
def detect_yavg_events(yavg: list[float],
                       flash_threshold: float,
                       blank_threshold: float,
                       min_event_frames: int,
                       merge_gap: int,
                       max_flash_frames: int) -> list[dict]:
    """
    Detect multi-frame blank/flash dropout events from YAVG data.

    Two event types are reported:
      flash+blank — flash (within max_flash_frames) accompanied by at least
                    one frame below blank_threshold; classic TRV330 dropout.
      blank       — sub-threshold blank with no flash component.

    Suppressed (not reported):
      - Flash-only events (no blank): sustained bright content (sky, beach)
        or scene lighting flashes that produce no signal collapse.
      Note: events with a genuine blank (YAVG < blank_threshold) are always
      reported regardless of flash_frame_count.
    """
    n = len(yavg)

    # Mark anomalous frames
    anomalous = [
        1 if (y > flash_threshold or y < blank_threshold) else 0
        for y in yavg
    ]

    # Merge short gaps between anomalous runs
    i = 0
    while i < n:
        if anomalous[i] == 1:
            j = i
            while j < n and anomalous[j] == 1:
                j += 1
            gap_start = j
            gap_end = j
            while gap_end < n and anomalous[gap_end] == 0:
                gap_end += 1
            if gap_end < n and (gap_end - gap_start) <= merge_gap:
                for k in range(gap_start, gap_end):
                    anomalous[k] = 1
            i = j
        else:
            i += 1

    # Collect runs into events
    events = []
    i = 0
    while i < n:
        if anomalous[i] == 1:
            start = i
            while i < n and anomalous[i] == 1:
                i += 1
            end = i - 1
            frame_count = end - start + 1
            if frame_count >= min_event_frames:
                window = yavg[start:end + 1]
                flash_frame_count = sum(1 for y in window if y > flash_threshold)
                has_blank = any(y < blank_threshold for y in window)

                if has_blank:
                    # Classic dropout: sub-threshold blank is present.
                    # Always report regardless of flash_frame_count — a genuine
                    # blank (MinY < blank_threshold) confirms signal loss even
                    # when the flash component is long.
                    etype = "flash+blank" if flash_frame_count > 0 else "blank"
                    events.append({
                        "start_frame": start,
                        "end_frame": end,
                        "frame_count": frame_count,
                        "peak_value": max(window),
                        "min_value": min(window),
                        "type": etype,
                        "metric": "YAVG",
                    })
                elif flash_frame_count > max_flash_frames:
                    # No blank and sustained bright content (sky, beach,
                    # tape-end signal): suppress.
                    pass

        else:
            i += 1

    return events


# ---------------------------------------------------------------------------
# YDIF spike detection
# ---------------------------------------------------------------------------
def detect_ydif_spikes(ydif: list[float],
                       yavg: list[float],
                       ydif_threshold: float,
                       yavg_dev_min: float) -> list[dict]:
    """
    Detect one- and two-frame glitches from YDIF data.

    A single-frame glitch produces two consecutive high-YDIF frames:
      frame N:   high YDIF — bad frame differs from the previous good frame
      frame N+1: high YDIF — return to normal differs from the bad frame
    A two-frame glitch produces three, the middle one between the two bad
    frames; three or more bad frames (four high-YDIF frames) are the
    corruption rule's (detect_ydif_runs).

    A scene cut produces only one high-YDIF frame, so requiring two
    consecutive spikes suppresses cuts without requiring YMIN/YMAX checks.

    The reported frames are the bad ones, between the spikes.
    """
    n = len(ydif)
    events = []

    i = 1  # YDIF[0] is always 0 (no previous frame)
    while i < n - 1:
        if (ydif[i] >= ydif_threshold and ydif[i + 1] >= ydif_threshold and i + 3 < n
                and ydif[i + 2] >= ydif_threshold and ydif[i + 3] < ydif_threshold):
            # Two bad frames, i and i+1: three high-YDIF frames -- into the
            # first, between the two, out of the second -- then normal. The
            # line scan cannot see such a frame when both its fields are
            # garbled, and the corruption rule wants four. Camera motion also
            # makes three high frames; a glitch leaves the luma it jumped
            # from, and the picture comes back to it: the bad frames stand
            # yavg_dev_min off the frames either side, and those two agree to
            # within half that.
            before, after = yavg[i - 1], yavg[i + 2]
            neighbour_avg = (before + after) / 2.0
            yavg_deviation = max(abs(yavg[i] - neighbour_avg), abs(yavg[i + 1] - neighbour_avg))
            if yavg_deviation >= yavg_dev_min and abs(after - before) < yavg_dev_min / 2.0:
                events.append({
                    "start_frame": i,
                    "end_frame": i + 1,
                    "frame_count": 2,
                    "peak_value": max(yavg[i], yavg[i + 1], key=lambda v: abs(v - neighbour_avg)),
                    "min_value": min(yavg[i], yavg[i + 1]),
                    "peak_ydif": max(ydif[i:i + 3]),
                    "yavg_dev": yavg_deviation,
                    "type": "spike",
                    "metric": "YDIF",
                })
            i += 3  # past the return frame regardless
        elif ydif[i] >= ydif_threshold and ydif[i + 1] >= ydif_threshold:
            # Frame i is the bad frame: ydif[i] = diff(frame[i-1], frame[i])
            # ydif[i+1] = diff(frame[i], frame[i+1]) — return to normal
            # Require frame i+2 is below threshold -- exactly two consecutive
            # high-YDIF frames means a single-frame glitch; more than three
            # means camera motion or a scene transition, which we suppress.
            if i + 2 < n and ydif[i + 2] < ydif_threshold:
                # Also require a significant YAVG deviation from neighbours.
                # Camera motion has high YDIF but YAVG stays within the
                # normal scene range. A genuine glitch causes an abrupt
                # luma excursion visible as a large deviation from neighbours.
                prev_yavg = yavg[i - 1] if i > 0 else yavg[i + 1]
                next_yavg = yavg[i + 1]
                neighbour_avg = (prev_yavg + next_yavg) / 2.0
                yavg_deviation = abs(yavg[i] - neighbour_avg)
                if yavg_deviation >= yavg_dev_min:
                    events.append({
                        "start_frame": i,
                        "end_frame": i,
                        "frame_count": 1,
                        "peak_value": yavg[i],
                        "min_value": yavg[i],
                        "peak_ydif": max(ydif[i], ydif[i + 1]),
                        "yavg_dev": yavg_deviation,
                        "type": "spike",
                        "metric": "YDIF",
                    })
            i += 2  # skip past the return frame regardless
        else:
            i += 1

    return events




# ---------------------------------------------------------------------------
# Sustained-YDIF corruption detection
# ---------------------------------------------------------------------------
def detect_ydif_runs(ydif: list[float],
                     yavg: list[float],
                     ydif_threshold: float,
                     min_run_frames: int,
                     peak_ydif_min: float,
                     yavg_stdev_min: float) -> list[dict]:
    """
    Detect multi-frame corruption events from sustained high-YDIF runs.

    DV codec error concealment can produce several consecutive corrupt frames
    that are visually obvious (pixel blocks, colour streaking, noise) but
    whose mean luma (YAVG) stays in the normal scene range, making them
    invisible to the YAVG detector.  These events produce a sustained run of
    high YDIF values rather than the isolated two-frame signature of a
    single-frame spike.

    A run of min_run_frames or more consecutive frames all with
    YDIF >= ydif_threshold is reported as a "corrupt" event.  The minimum
    run length must be > 2 to avoid overlap with the spike detector (which
    requires exactly 2 consecutive high-YDIF frames); the default of 4
    frames gives reliable separation from spike events and camera motion
    bursts at 29.97fps.

    A run is only reported if it passes at least one of two guards that
    distinguish genuine corruption from camera motion (which can also sustain
    YDIF just above threshold):
      Peak YDIF guard:  max YDIF in the run >= peak_ydif_min.
      YAVG stdev guard: stdev of YAVG within the run >= yavg_stdev_min.
    This suppresses smooth/moderate motion (e.g. a pan) whose per-frame YDIF
    clears the threshold but whose peak stays modest and whose luma is stable.

    Peak and mean YDIF are recorded for reference.  The reported start_frame
    is the first high-YDIF frame (i.e. the frame whose YDIF[i] measures the
    difference from the preceding frame — the preceding frame is still good).
    """
    n = len(ydif)
    events = []
    i = 1  # YDIF[0] is always 0

    while i < n:
        if ydif[i] >= ydif_threshold:
            # Walk forward to find the end of the run
            j = i
            while j < n and ydif[j] >= ydif_threshold:
                j += 1
            run_len = j - i
            if run_len >= min_run_frames:
                window_ydif = ydif[i:j]
                window_yavg = yavg[i:j]
                peak_ydif = max(window_ydif)
                mean_yavg = sum(window_yavg) / run_len
                yavg_stdev = (
                    sum((y - mean_yavg) ** 2 for y in window_yavg) / run_len
                ) ** 0.5
                # Require at least one guard to pass to suppress motion FP
                if peak_ydif >= peak_ydif_min or yavg_stdev >= yavg_stdev_min:
                    events.append({
                        "start_frame": i,
                        "end_frame": j - 1,
                        "frame_count": run_len,
                        "peak_value": max(window_yavg),
                        "min_value": min(window_yavg),
                        "peak_ydif": peak_ydif,
                        "mean_ydif": sum(window_ydif) / run_len,
                        "type": "corrupt",
                        "metric": "YDIF",
                    })
            i = j  # skip past the run
        else:
            i += 1

    return events

# ---------------------------------------------------------------------------
# Row-band spatial detection (opt-in via --rows)
# ---------------------------------------------------------------------------
def probe_dimensions(input_file: str) -> tuple[int, int]:
    """
    Probe pixel (width, height) of the first video stream via ffprobe.
    Falls back to NTSC-DV 720x480 if the probe fails.
    """
    cmd = [
        "ffprobe", "-v", "error",
        "-select_streams", "v:0",
        "-show_entries", "stream=width,height",
        "-of", "default=nw=1:nk=1",
        input_file,
    ]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        w, h = result.stdout.split()
        return int(w), int(h)
    except Exception:
        pass
    print(f"WARNING: could not probe dimensions from {input_file}; "
          f"using fallback 720x480", file=sys.stderr)
    return 720, 480


def addressed(columns: dict, first_frame: int, seek_secs: float, fps: float) -> dict:
    """The same per-frame columns with the frame of the file each row is and
    the time it was shown at in front of them.

    Every one of these series is indexed from the first frame decoded, which
    is the seek point and not the start of the file. Without the address a
    row can only be read against its own row number, so two series of one
    scan cannot be put side by side, and none of them against an event, a
    timecode or a second scan of the same tape. The columns are generated
    rather than measured, but they are what makes the measurements usable."""
    n = min((len(v) for v in columns.values()), default=0)
    return {"frame": [first_frame + i for i in range(n)],
            "secs": [round(seek_secs + i / fps, 6) for i in range(n)],
            **columns}


def write_series(out_dir: str, name: str, columns: dict) -> str | None:
    """One pass's per-frame series as a gzipped TSV: a header naming each
    column, then a row per frame.

    Text, because these outlive the tool that wrote them and have to be
    readable by whatever asks the next question; gzipped, because a
    two-hour tape is two hundred thousand rows. Columns of unequal length
    are cut to the shortest: they are frame-indexed and a ragged tail would
    put a row's figures against the wrong frame."""
    import gzip
    columns = {k: v for k, v in columns.items() if v}
    if not columns:
        return None
    os.makedirs(out_dir, exist_ok=True)
    n = min(len(v) for v in columns.values())
    if max(len(v) for v in columns.values()) != n:
        print(f"  WARNING: {name}: columns of unequal length "
              f"({n}-{max(len(v) for v in columns.values())}); cut to the shortest",
              file=sys.stderr)
    path = os.path.join(out_dir, f"{name}.tsv.gz")
    keys = sorted(columns)
    with gzip.open(path, "wt", encoding="utf-8") as fh:
        fh.write("\t".join(keys) + "\n")
        for i in range(n):
            fh.write("\t".join(
                ("" if columns[k][i] is None else
                 f"{columns[k][i]:.6g}" if isinstance(columns[k][i], float) else str(columns[k][i]))
                for k in keys) + "\n")
    return path


def probe_codec(input_file: str) -> str:
    """The first video stream's codec name ("dvvideo", "mpeg2video", ...),
    or "" when it cannot be probed."""
    cmd = ["ffprobe", "-v", "error", "-select_streams", "v:0",
           "-show_entries", "stream=codec_name", "-of", "default=nw=1:nk=1", input_file]
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout.strip()
    except Exception:
        return ""


def probe_container(input_file: str) -> str:
    """The container ffprobe demuxes the file as ("dv" for a raw DV stream,
    "avi", "mov,mp4,m4a,3gp,3g2,mj2", ...), or "" when it cannot be probed."""
    cmd = ["ffprobe", "-v", "error", "-show_entries", "format=format_name",
           "-of", "csv=p=0", input_file]
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout.strip()
    except Exception:
        return ""


def raw_dv_frame_bytes(input_file: str, fps: float) -> int:
    """The DV frame size of a RAW DV stream, or 0 for anything else.

    Reading the VAUX pack out of each frame without decoding depends on the
    file being nothing but DV frames of one fixed size, so the file has to be
    shown to be that, not merely to contain DV: a probe that failed says
    nothing, and DV in an AVI or a MOV reports the same codec while its
    frames sit behind container headers, where this arithmetic would walk
    off into them. NTSC is 120000 bytes a frame and PAL 144000. The probed
    frame rate selects the standard before file-size divisibility verifies
    it: a PAL file lasting a whole number of seconds is divisible by both
    sizes, so divisibility alone cannot distinguish the two. A whole number
    of frames must fill the file exactly."""
    frame_bytes = raw_dv_standard_bytes(input_file, fps)
    size = os.path.getsize(input_file)
    return frame_bytes if frame_bytes and size and size % frame_bytes == 0 else 0


def raw_dv_standard_bytes(input_file: str, fps: float) -> int:
    """The frame size a raw DV stream of this frame rate must have (120000
    NTSC, 144000 PAL), whatever its file size; 0 for anything that is not a
    raw DV stream."""
    if probe_codec(input_file) != "dvvideo" or probe_container(input_file) != "dv":
        return 0
    if abs(fps - 25.0) < 0.1:
        return 144000
    if abs(fps - 30000 / 1001) < 0.1:
        return 120000
    return 0


def dv_recording_times(input_file: str, start_secs: float = 0.0,
                      duration_secs: float | None = None, fps: float = 29.97) -> dict:
    """The recording time the camcorder wrote into each DV frame.

    A dropped frame, a re-cued tape or a recording restarted mid-tape shows
    here and nowhere else in this tool: the picture either side of such a
    seam can be perfectly good. DV frames are fixed size, so this is a read
    of the file rather than a decode of it -- which is also why it is asked
    only of a raw DV stream: anything else has no fixed frame size, and the
    same arithmetic would walk through it returning nothing, having read the
    whole file to do so."""
    frame_bytes = raw_dv_frame_bytes(input_file, fps)
    if not frame_bytes:
        what = probe_codec(input_file) or "unreadable"
        print(f"  recording times: {os.path.basename(input_file)} is {what}, not a raw DV "
              f"stream; skipped", file=sys.stderr)
        return {}
    try:
        sys.path.insert(0, os.path.join(HERE_ROOT, "lib"))
        import dv_recording_time as drt
    except Exception as exc:                       # not a DV file, or the module moved
        print(f"  recording times unavailable: {exc}", file=sys.stderr)
        return {}
    size = os.path.getsize(input_file)
    first = round(start_secs * fps)
    total = size // frame_bytes - first
    if duration_secs:
        total = min(total, int(duration_secs * fps) + 1)
    secs: list = []
    with open(input_file, "rb") as fh:
        fh.seek(first * frame_bytes)
        for _ in range(max(0, total)):
            buf = fh.read(frame_bytes)
            if len(buf) < frame_bytes:
                break
            try:
                t = drt.inspect_frame(buf, 10).get("VAUX", {}).get("time")
            except Exception:
                t = None
            secs.append(None if not t else t[0] * 3600 + t[1] * 60 + t[2])
    return addressed({"recording_secs": secs}, first, first / fps, fps)


def run_frame_metrics(input_file: str,
                      start_time: str | None,
                      duration: str | None,
                      fps: float,
                      progress_interval: int = 1800) -> dict:
    """Every per-frame figure four filters can report from one decode.

    signalstats gives 28 metrics a frame and the detectors use two of them;
    the rest are already computed and thrown away. idet says whether a field
    was repeated and which order the frame is in, scdet scores a scene
    change, and showinfo's plane checksums identify a frame exactly -- a
    duplicate frame is two frames with the same checksum, which needs no
    threshold at all. Chained, the four cost about a tenth more than
    signalstats alone, where separately they would cost four decodes.

    Returns {key: [value per frame]}, keys as the filters name them
    ("YAVG", "UDIF", "idet.repeated.top", "scd.score", "checksum", ...).
    """
    meta = tempfile.mktemp(suffix="_metrics.txt")
    graph = ("signalstats,idet,freezedetect=n=0.001:d=0.1,scdet=threshold=10,"
             f"showinfo,metadata=print:file={meta}")
    # showinfo reports at info level, so the run cannot be quietened past it.
    cmd = ["ffmpeg", "-nostdin", "-v", "info"]
    if start_time:
        cmd += ["-ss", start_time]
    cmd += ["-i", input_file]
    if duration:
        cmd += ["-t", duration]
    cmd += ["-an", "-vf", graph, "-f", "null", "-"]
    series: dict[str, list] = {}
    seek = parse_seek_seconds(start_time) if start_time else 0.0
    checksums: list[str] = []
    try:
        # showinfo writes its checksums to stderr, one line per frame, in the
        # same order the metadata file is written. Read as they come, they
        # also count the frames for the progress lines.
        tail: collections.deque[str] = collections.deque(maxlen=40)
        last_progress = 0
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        for line in proc.stderr:
            tail.append(line)
            m = re.search(r"checksum:([0-9A-Fa-f]+)", line)
            if m:
                checksums.append(m.group(1))
                if len(checksums) - last_progress >= progress_interval:
                    report_progress(len(checksums), fps, seek)
                    last_progress = len(checksums)
        if proc.wait() != 0:
            raise PassFailed(f"frame-metric pass: ffmpeg exited with status {proc.returncode}:\n"
                             f"{''.join(tail)[-2000:]}")
        # Every key is filled for every frame, blank where a filter said
        # nothing: scdet reports scd.time only when a scene changes, and a
        # column that skips those frames would put every later value against
        # the wrong one.
        rows: list[dict] = []
        frame: dict = {}
        with open(meta) as fh:
            for line in fh:
                if line.startswith("frame:"):
                    if frame:
                        rows.append(frame)
                    # Every row says which frame of the file it is and when,
                    # so a series can be read against another pass, against
                    # an event or against the tape, rather than only against
                    # its own row number.
                    hm = re.match(r"frame:(\d+)\s+pts:\S+\s+pts_time:(-?[0-9.]+)", line)
                    frame = {}
                    if hm:
                        frame["frame"] = round(seek * fps) + int(hm.group(1))
                        frame["secs"] = round(seek + float(hm.group(2)), 6)
                m = re.match(r"lavfi\.([A-Za-z0-9_.]+)=(.*)", line.strip())
                if m:
                    key = m.group(1).replace("signalstats.", "")
                    try:
                        frame[key] = float(m.group(2))
                    except ValueError:
                        frame[key] = m.group(2)
        if frame:
            rows.append(frame)
        # frame and secs first: they address every other column.
        keys = sorted({k for r in rows for k in r} - {"frame", "secs"})
        for key in ["frame", "secs"] + keys:
            series[key] = [r.get(key) for r in rows]
    finally:
        if os.path.exists(meta):
            os.remove(meta)
    if checksums:
        series["checksum"] = checksums[:max((len(v) for v in series.values()), default=0)]
    check_pass("frame-metric pass", 0, len(series.get("frame", [])),
               expected_frames(input_file, start_time, duration, fps))
    return series


def run_audio_series(input_file: str,
                     start_time: str | None,
                     duration: str | None,
                     ffmpeg: str = "ffmpeg") -> dict:
    """Per-window audio figures: level, dynamics, clipping, channel balance.

    Nothing in this tool has ever measured the audio, so a mute, a click or
    one channel lost passes unremarked however carefully the picture is
    examined. astats reports per channel; aspectralstats adds the spectral
    shape a click or a dropout disturbs, and exists only in newer ffmpeg, so
    it is asked for and done without if the build has no such filter.

    Returns {key: [value per window]} with "secs" the first column -- the
    window's own timestamp, on the file's timeline -- plus "silence", the
    mutes silencedetect found, as (start, end) seconds on that same timeline.
    """
    meta = tempfile.mktemp(suffix="_audio.txt")
    series: dict[str, list] = {}
    for graph in (f"astats=metadata=1:reset=1,aspectralstats=measure=all,"
                  f"silencedetect=n=-50dB:d=0.1,ametadata=print:file={meta}",
                  f"astats=metadata=1:reset=1,silencedetect=n=-50dB:d=0.1,"
                  f"ametadata=print:file={meta}"):
        cmd = [ffmpeg, "-nostdin", "-v", "info"]
        if start_time:
            cmd += ["-ss", start_time]
        cmd += ["-i", input_file]
        if duration:
            cmd += ["-t", duration]
        cmd += ["-map", "0:a:0", "-af", graph, "-f", "null", "-"]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode == 0:
            break
        if os.path.exists(meta):
            os.remove(meta)
    else:
        raise PassFailed(f"audio pass: ffmpeg exited with status {r.returncode}:\n{r.stderr[-2000:]}")
    # The audio filters report per window of samples, not per video frame, so
    # a row number here is not a frame number and cannot be read as one; each
    # window carries the time it covers instead, on the same timeline as the
    # video series and the events.
    seek = parse_seek_seconds(start_time) if start_time else 0.0
    rows: list[dict] = []
    window: dict = {}
    try:
        with open(meta) as fh:
            for line in fh:
                line = line.strip()
                hm = re.match(r"frame:(\d+)\s+pts:\S+\s+pts_time:(-?[0-9.]+)", line)
                if hm:
                    if window:
                        rows.append(window)
                    window = {"secs": round(seek + float(hm.group(2)), 6)}
                    continue
                m = re.match(r"lavfi\.(astats|aspectralstats)\.([A-Za-z0-9_.]+)=(.*)", line)
                if m:
                    try:
                        window[f"{m.group(1)}.{m.group(2)}"] = float(m.group(3))
                    except ValueError:
                        pass
        if window:
            rows.append(window)
    finally:
        if os.path.exists(meta):
            os.remove(meta)
    for key in ["secs"] + sorted({k for w in rows for k in w} - {"secs"}):
        series[key] = [w.get(key) for w in rows]
    # silencedetect times are on the decoded output, which starts at the seek.
    series["silence"] = [(seek + float(a), seek + float(b)) for a, b in
                         zip(re.findall(r"silence_start: (-?[0-9.]+)", r.stderr),
                             re.findall(r"silence_end: (-?[0-9.]+)", r.stderr))]
    return series


def run_signalstats_bands(input_file: str,
                          start_time: str | None,
                          duration: str | None,
                          width: int,
                          band_height: int,
                          n_bands: int,
                          fps: float = 29.97,
                          seek_offset: float = 0.0,
                          progress_interval: int = 1800,
                          pts_out: list[float] | None = None) -> list[list[float]]:
    """
    Run signalstats on N horizontal bands of the frame in a single decode.

    The input is decoded once and split into n_bands branches; each branch is
    cropped to one horizontal band and run through signalstats, writing its
    per-frame metadata to a separate temp file.  This costs one decode plus
    N cheap filter chains, rather than N full decodes.

    Progress is streamed via ffmpeg -progress (frame=N lines) so the pass is
    not silent on long scans.

    Returns a list of n_bands lists, each the per-frame YDIF series for that
    band (index 0 = topmost band).  Series are truncated to the shortest
    length so they are index-aligned by frame.

    With pts_out, each frame's own timestamp is collected alongside, the way
    run_field_disparity_bands does: a caller mapping a moment onto this
    series cannot count frames from the seek, because a seek into an MPEG-PS
    lands a few frames from where it was asked to.
    """
    tmp_files = [tempfile.mktemp(suffix=f"_band{b}.txt") for b in range(n_bands)]

    # Build the split + per-band crop/signalstats filtergraph.
    labels = "".join(f"[b{b}]" for b in range(n_bands))
    parts = [f"[0:v]split={n_bands}{labels}"]
    for b in range(n_bands):
        y = b * band_height
        parts.append(
            f"[b{b}]crop={width}:{band_height}:0:{y},"
            f"signalstats,metadata=print:file={tmp_files[b]}[o{b}]"
        )
    filtergraph = ";".join(parts)

    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start_time:
        cmd += ["-ss", start_time]
    if pts_out is not None:
        cmd += ["-copyts"]
    cmd += ["-i", input_file]
    if duration:
        if pts_out is not None:
            # -copyts and -t disagree about where the clock starts, so the
            # window is cut by frame count instead.
            cmd += ["-frames:v", str(int(float(duration) * fps) + 2)]
        else:
            cmd += ["-t", duration]
    cmd += ["-filter_complex", filtergraph]
    for b in range(n_bands):
        cmd += ["-map", f"[o{b}]"]
    # -progress pipe:1 streams machine-readable key=value lines (incl. frame=N)
    # so we can report progress during this otherwise-silent pass.
    cmd += ["-progress", "pipe:1", "-f", "null", "-"]

    # ffmpeg's messages go to a file, which cannot fill and stop ffmpeg mid-pass
    # the way a pipe read only at the end does on a capture with many decode errors.
    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errors, text=True)
    last_progress = 0
    try:
        for line in proc.stdout:
            m = re.match(r"frame=(\d+)", line.strip())
            if m:
                frame_count = int(m.group(1))
                if frame_count - last_progress >= progress_interval:
                    report_progress(frame_count, fps, seek_offset)
                    last_progress = frame_count
    finally:
        proc.stdout.close()
        proc.wait()
        errors.seek(0)
        stderr_text = errors.read().decode("utf-8", "replace")
        errors.close()

    if proc.returncode != 0:
        for fpath in tmp_files:
            if os.path.exists(fpath):
                os.remove(fpath)
        raise PassFailed(f"row-band signalstats pass: ffmpeg exited with status {proc.returncode}:\n{str(stderr_text)[-2000:]}")

    bands_ydif: list[list[float]] = []
    for b, fpath in enumerate(tmp_files):
        ydif_series: list[float] = []
        want_pts = pts_out is not None and b == 0     # one band's timestamps serve all
        try:
            with open(fpath) as fh:
                pending = None
                pending_pts = seen_pts = float("nan")
                for line in fh:
                    m_yavg = re.search(r"signalstats\.YAVG=([0-9.]+)", line)
                    m_ydif = re.search(r"signalstats\.YDIF=([0-9.]+)", line)
                    if m_yavg:
                        if pending is not None:
                            ydif_series.append(pending)
                            if want_pts:
                                pts_out.append(pending_pts)
                        pending = 0.0  # default if no YDIF line this frame
                        pending_pts = seen_pts
                    elif m_ydif:
                        pending = float(m_ydif.group(1))
                    elif want_pts:
                        m_pts = re.search(r"pts_time:(-?[0-9.]+)", line)
                        if m_pts:
                            seen_pts = float(m_pts.group(1))
                if pending is not None:
                    ydif_series.append(pending)
                    if want_pts:
                        pts_out.append(pending_pts)
        finally:
            if os.path.exists(fpath):
                os.remove(fpath)
        bands_ydif.append(ydif_series)

    if bands_ydif:
        min_len = min(len(s) for s in bands_ydif)
        bands_ydif = [s[:min_len] for s in bands_ydif]
        if pts_out is not None:
            del pts_out[min_len:]
    check_pass("row-band signalstats pass", 0, len(bands_ydif[0]) if bands_ydif else 0,
               expected_frames(input_file, start_time, duration, fps))
    return bands_ydif


def run_field_disparity_bands(input_file: str,
                              start_time: str | None,
                              duration: str | None,
                              width: int,
                              height: int,
                              band_height: int,
                              n_bands: int,
                              fps: float = 29.97,
                              seek_offset: float = 0.0,
                              progress_interval: int = 1800,
                              pts_out: list[float] | None = None) -> dict:
    """
    Per-band mean |even line - odd line| within each frame, in one decode.

    The frame is deinterleaved (il: even lines to the top half, odd lines to
    the bottom half), the halves are subtracted (blend=difference), and the
    half-height difference image is split into n_bands strips whose mean is
    read back as signalstats YAVG. Band b covers frame rows
    [b*band_height, (b+1)*band_height), i.e. band_height/2 lines of each field.

    Returns {"intra": bands, "even": bands, "odd": bands}, each a list of
    n_bands per-frame series (index 0 = topmost band) truncated to a common
    length so they are index-aligned by frame; {} on failure. With pts_out,
    -copyts keeps the original timestamps and each frame's pts_time (from the
    first band's metadata) is appended, index-aligned with the series.
    """
    # Three series per band, from one decode: the intra-frame disparity
    # |even - odd|, and each field's change from its own previous copy,
    # |even_t - even_t-1| and |odd_t - odd_t-1| (tblend difference). A track
    # defect changes one field against its history and not the other; motion
    # and fine texture change both.
    kinds = ("intra", "even", "odd")
    tmp_files = {k: [tempfile.mktemp(suffix=f"_field_{k}{b}.txt") for b in range(n_bands)]
                 for k in kinds}
    half = height // 2
    strip = band_height // 2
    parts = [
        "[0:v]format=gray,il=l=d:c=d,split[fe][fo]",
        f"[fe]crop={width}:{half}:0:0,split[e1][e2]",
        f"[fo]crop={width}:{half}:0:{half},split[o1][o2]",
        "[e1][o1]blend=all_mode=difference,split=%d%s" % (
            n_bands, "".join(f"[intra{b}]" for b in range(n_bands))),
        "[e2]tblend=all_mode=difference,split=%d%s" % (
            n_bands, "".join(f"[even{b}]" for b in range(n_bands))),
        "[o2]tblend=all_mode=difference,split=%d%s" % (
            n_bands, "".join(f"[odd{b}]" for b in range(n_bands))),
    ]
    for k in kinds:
        for b in range(n_bands):
            parts.append(
                f"[{k}{b}]crop={width}:{strip}:0:{b * strip},"
                f"signalstats,metadata=print:file={tmp_files[k][b]}[out_{k}{b}]"
            )
    filtergraph = ";".join(parts)

    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start_time:
        cmd += ["-ss", start_time]
    if pts_out is not None:
        cmd += ["-copyts"]
    cmd += ["-i", input_file]
    if duration:
        if pts_out is not None:
            cmd += ["-frames:v", str(int(float(duration) * fps) + 2)]
        else:
            cmd += ["-t", duration]
    cmd += ["-filter_complex", filtergraph]
    for k in kinds:
        for b in range(n_bands):
            cmd += ["-map", f"[out_{k}{b}]"]
    cmd += ["-progress", "pipe:1", "-f", "null", "-"]

    # ffmpeg's messages go to a file, which cannot fill and stop ffmpeg mid-pass
    # the way a pipe read only at the end does on a capture with many decode errors.
    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errors, text=True)
    last_progress = 0
    try:
        for line in proc.stdout:
            m = re.match(r"frame=(\d+)", line.strip())
            if m:
                frame_count = int(m.group(1))
                if frame_count - last_progress >= progress_interval:
                    report_progress(frame_count, fps, seek_offset)
                    last_progress = frame_count
    finally:
        proc.stdout.close()
        proc.wait()
        errors.seek(0)
        stderr_text = errors.read().decode("utf-8", "replace")
        errors.close()

    all_tmp = [f for k in kinds for f in tmp_files[k]]
    if proc.returncode != 0:
        for fpath in all_tmp:
            if os.path.exists(fpath):
                os.remove(fpath)
        raise PassFailed(f"field-disparity pass: ffmpeg exited with status {proc.returncode}:\n"
                         f"{str(stderr_text)[-2000:]}")

    result: dict[str, list[list[float]]] = {}
    for k in kinds:
        bands: list[list[float]] = []
        for bi, fpath in enumerate(tmp_files[k]):
            series: list[float] = []
            want_pts = pts_out is not None and k == "intra" and bi == 0
            seen_pts = float("nan")
            try:
                with open(fpath) as fh:
                    for line in fh:
                        m_yavg = re.search(r"signalstats\.YAVG=([0-9.]+)", line)
                        if m_yavg:
                            series.append(float(m_yavg.group(1)))
                            if want_pts:
                                pts_out.append(seen_pts)
                        elif want_pts:
                            m_pts = re.search(r"pts_time:(-?[0-9.]+)", line)
                            if m_pts:
                                seen_pts = float(m_pts.group(1))
            finally:
                if os.path.exists(fpath):
                    os.remove(fpath)
            bands.append(series)
        result[k] = bands
    lengths = [len(x) for k in kinds for x in result[k]]
    min_len = min(lengths) if lengths else 0
    # tblend compares each frame with the one before, so the field series
    # start at the second frame: a whole file gives one fewer than it holds.
    whole = expected_frames(input_file, start_time, duration, fps)
    check_pass("field-disparity pass", 0, min_len, None if whole is None else max(0, whole - 1))
    if min_len == 0:
        return {}
    if pts_out is not None:
        del pts_out[min_len:]
    return {k: [x[:min_len] for x in result[k]] for k in kinds}


def run_sobel_bands(input_file: str,
                    start_time: str | None,
                    duration: str | None,
                    width: int,
                    band_height: int,
                    n_bands: int,
                    fps: float = 29.97,
                    seek_offset: float = 0.0,
                    progress_interval: int = 1800) -> list[list[float]]:
    """
    Per-band mean spatial gradient magnitude (edge energy), one decode.

    Parallels run_signalstats_bands, but each band is passed through the sobel
    operator before signalstats, and the metric read back is YAVG -- the mean
    luma of the sobel output, i.e. the average gradient magnitude in the band.
    Blocky DV/Hi8 corruption is full of sharp edges and reads HIGH; smooth
    natural content (including motion blur) reads low.  This is the spatial
    discriminator the temporal YDIF metric cannot provide.

    sobel outputs gradient magnitude (always >= 0), so no sign clipping issue.
    format=gray restricts the work to the luma plane.

    Returns n_bands per-frame YAVG series (index 0 = topmost band), truncated
    to the shortest length so they are index-aligned with the YDIF series.
    """
    tmp_files = [tempfile.mktemp(suffix=f"_sb{b}.txt") for b in range(n_bands)]

    labels = "".join(f"[b{b}]" for b in range(n_bands))
    parts = [f"[0:v]split={n_bands}{labels}"]
    for b in range(n_bands):
        y = b * band_height
        # crop -> gray -> sobel -> yuv420p -> signalstats.
        #
        # ffmpeg 4.4's signalstats only produces correct per-frame YAVG when it
        # is fed a freshly reformatted LIMITED-RANGE planar frame: given the
        # sobel output directly (gray, or native yuv411p) it reports YAVG=0 for
        # every frame after the first, and the full-range yuvj420p variant
        # triggers the same bug.  yuv420p is the one format that works.
        #
        # yuv420p is limited-range, so the conversion maps the full-range sobel
        # output G to luma 16 + (219/255)*G -- a fixed affine offset.  We invert
        # it in the parser (see SOBEL_RANGE_* below) to recover true 0..255 edge
        # energy, rather than letting the +16 floor compress the spatial-jump
        # ratios.  format=gray first keeps sobel on the luma plane only.
        parts.append(
            f"[b{b}]crop={width}:{band_height}:0:{y},format=gray,sobel,"
            f"format=yuv420p,signalstats,metadata=print:file={tmp_files[b]}[o{b}]"
        )
    filtergraph = ";".join(parts)

    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start_time:
        cmd += ["-ss", start_time]
    cmd += ["-i", input_file]
    if duration:
        cmd += ["-t", duration]
    cmd += ["-filter_complex", filtergraph]
    for b in range(n_bands):
        cmd += ["-map", f"[o{b}]"]
    cmd += ["-progress", "pipe:1", "-f", "null", "-"]

    # ffmpeg's messages go to a file, which cannot fill and stop ffmpeg mid-pass
    # the way a pipe read only at the end does on a capture with many decode errors.
    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errors, text=True)
    last_progress = 0
    try:
        for line in proc.stdout:
            m = re.match(r"frame=(\d+)", line.strip())
            if m:
                frame_count = int(m.group(1))
                if frame_count - last_progress >= progress_interval:
                    report_progress(frame_count, fps, seek_offset, "  (spatial)")
                    last_progress = frame_count
    finally:
        proc.stdout.close()
        proc.wait()
        errors.seek(0)
        stderr_text = errors.read().decode("utf-8", "replace")
        errors.close()

    if proc.returncode != 0:
        for fpath in tmp_files:
            if os.path.exists(fpath):
                os.remove(fpath)
        raise PassFailed(f"row-band sobel pass: ffmpeg exited with status {proc.returncode}:\n{str(stderr_text)[-2000:]}")

    # Every frame emits exactly one YAVG line, so a straight collection in file
    # order yields one value per frame (no first-frame special case, unlike
    # YDIF which is absent on frame 0).  Each YAVG is the sobel edge energy
    # carried through a full->limited range conversion (see the filtergraph
    # note); invert that here to recover true 0..255 edge energy.
    bands_sp: list[list[float]] = []
    for fpath in tmp_files:
        series: list[float] = []
        try:
            with open(fpath) as fh:
                for line in fh:
                    m = re.search(r"signalstats\.YAVG=([0-9.]+)", line)
                    if m:
                        raw = float(m.group(1))
                        g = (raw - SOBEL_RANGE_OFFSET) * SOBEL_RANGE_SCALE
                        series.append(g if g > 0.0 else 0.0)
        finally:
            if os.path.exists(fpath):
                os.remove(fpath)
        bands_sp.append(series)

    if bands_sp:
        min_len = min(len(s) for s in bands_sp)
        bands_sp = [s[:min_len] for s in bands_sp]
    check_pass("row-band sobel pass", 0, len(bands_sp[0]) if bands_sp else 0,
               expected_frames(input_file, start_time, duration, fps))
    return bands_sp


def detect_row_band_events(bands_ydif: list[list[float]],
                           ratio: float,
                           floor: float,
                           min_frames: int,
                           jump: float,
                           baseline_win: int,
                           return_frac: float,
                           bands_spatial: list[list[float]] | None = None,
                           spatial_jump: float = 0.0) -> list[dict]:
    """
    Detect spatially-local horizontal-band defects from per-band YDIF series.

    For each frame the band with the highest YDIF (the "hot" band) must clear
    THREE conditions to flag the frame:

        hot_ydif >= floor                       (ignore quiet scenes)
        hot_ydif >= ratio * median_others       (spatial: one band, not a flash)
        hot_ydif >= jump  * baseline_hot        (temporal: spike vs own history)

    The spatial gate compares the hot band to the median of the OTHER bands in
    the same frame: a full-frame flash lifts every band together so the ratio
    stays near 1 and is rejected.  The temporal gate compares the hot band to
    its OWN trailing-median YDIF over the previous `baseline_win` frames:
    sustained camera motion raises a band's baseline along with its level, so a
    steady-state value is not a jump and is rejected; only a sharp transient
    above the band's recent history passes.  A real horizontal dropout is both
    spatially local and a sharp transient, so it clears all three.

    The trailing baseline is a MEDIAN, so the one or two elevated onset frames
    of the event itself do not inflate it enough to mask the spike.

    Finally, a detected run is kept only if the dominant band RETURNS toward
    baseline after the run ends: the band's median over the `baseline_win`
    frames following the run must fall below `return_frac` x the run peak.  A
    genuine dropout is a transient that snaps back; a camera-motion onset clears
    the per-frame gates (it was quiet before) but then stays elevated, so its
    after-window remains high and it is rejected.  This is what removes the
    motion-onset false positives that survive the per-frame gates on busy
    footage.

    Optional spatial gate: when `bands_spatial` (per-band mean gradient
    magnitude from run_sobel_bands) is supplied and `spatial_jump` > 0, a frame
    is flagged only if the hot band's edge energy ALSO spikes above its own
    trailing-median baseline by `spatial_jump`x.  Blocky DV/Hi8 corruption fills
    the band with sharp edges (energy jumps), whereas a smooth one-frame motion
    blip -- temporally indistinguishable from a dropout -- does not.  This is
    the discriminator for the single-frame residual that temporal metrics
    cannot separate.

    Consecutive flagged frames are merged into one event; runs of at least
    min_frames are reported with type "band".  The 0-based hot-band index and
    the frame-height fraction it spans are recorded so the reviewer knows
    roughly where on screen to look.
    """
    if not bands_ydif:
        return []
    n_bands = len(bands_ydif)
    n_frames = len(bands_ydif[0])
    if n_bands < 2:
        return []  # need at least 2 bands to compare

    def median(vals: list[float]) -> float:
        s = sorted(vals)
        m = len(s)
        if m == 0:
            return 0.0
        return s[m // 2] if m % 2 else (s[m // 2 - 1] + s[m // 2]) / 2.0

    flagged = [False] * n_frames
    hot_band = [-1] * n_frames
    hot_val = [0.0] * n_frames
    for f in range(1, n_frames):  # frame 0 YDIF is 0
        col = [bands_ydif[b][f] for b in range(n_bands)]
        hb = max(range(n_bands), key=lambda b: col[b])
        others = [col[b] for b in range(n_bands) if b != hb]
        med = median(others)
        # Trailing baseline for the hot band over the previous baseline_win
        # frames (excludes the current frame so a spike cannot mask itself).
        base_lo = max(0, f - baseline_win)
        baseline = median(bands_ydif[hb][base_lo:f])
        if (col[hb] >= floor
                and col[hb] >= ratio * max(med, 1e-6)
                and col[hb] >= jump * max(baseline, 1e-6)):
            # Optional spatial confirmation: the hot band's edge energy must
            # also spike above its own recent baseline (blocky corruption),
            # which a smooth motion blip does not do.
            if bands_spatial is not None and spatial_jump > 0:
                sp = bands_spatial[hb][f]
                sp_lo = max(0, f - baseline_win)
                sp_base = median(bands_spatial[hb][sp_lo:f])
                if sp < spatial_jump * max(sp_base, 1e-6):
                    continue  # no edge-energy spike -> smooth motion, not blocky
            flagged[f] = True
            hot_band[f] = hb
            hot_val[f] = col[hb]

    events = []
    untested = 0
    f = 0
    while f < n_frames:
        if flagged[f]:
            start = f
            while f < n_frames and flagged[f]:
                f += 1
            end = f - 1
            run_len = end - start + 1
            if run_len >= min_frames:
                run_hot = [hot_band[k] for k in range(start, end + 1)]
                dominant = max(set(run_hot), key=run_hot.count)
                peak = max(hot_val[k] for k in range(start, end + 1))
                # After-return test: a genuine excursion snaps back to baseline,
                # whereas a sustained-motion onset stays elevated.  Reject the
                # run if the dominant band's median over the following
                # baseline_win frames does not fall below return_frac x peak.
                after_lo = end + 1
                after_hi = min(n_frames, after_lo + baseline_win)
                after_vals = bands_ydif[dominant][after_lo:after_hi]
                if not after_vals:
                    # The run reaches the end of what was decoded, so there
                    # is nothing to return to baseline in. Untested is not
                    # passed: reading the absent frames as quiet would hand
                    # a sustained pan at the end of a window the one piece
                    # of evidence that separates it from a dropout.
                    untested += 1
                    continue
                after_level = median(after_vals)
                if after_level > return_frac * peak:
                    continue  # band stayed hot -> motion, not a dropout
                frac_lo = dominant / n_bands
                frac_hi = (dominant + 1) / n_bands
                events.append({
                    "start_frame": start,
                    "end_frame": end,
                    "frame_count": run_len,
                    "peak_value": peak,
                    "min_value": peak,
                    "peak_ydif": peak,
                    "hot_band": dominant,
                    "n_bands": n_bands,
                    "band_frac": (frac_lo, frac_hi),
                    "type": "band",
                    "metric": "ROWYDIF",
                })
        else:
            f += 1
    if untested:
        print(f"NOTE: {untested} row-band run(s) reach the end of the decoded window, where the "
              f"return-to-baseline test cannot be applied; not reported. Scan a few seconds "
              f"further to judge them.", file=sys.stderr)

    return events


def detect_field_disparity_events(bands_disp: list[list[float]],
                                  ratio: float,
                                  floor: float,
                                  min_frames: int,
                                  jump: float,
                                  baseline_win: int,
                                  return_frac: float,
                                  bands_even: list[list[float]] | None = None,
                                  bands_odd: list[list[float]] | None = None,
                                  asym: float = 0.0) -> list[dict]:
    """
    Detect single-field band defects from per-band field-disparity series.

    The gates are those of detect_row_band_events, applied to a different
    measurement: the hot band's mean |even - odd| within the frame must clear
    an absolute floor, exceed `ratio` x the median of the other bands (one
    band, not whole-frame interlace motion), and exceed `jump` x its own
    trailing median over `baseline_win` frames (a transient, not a scene that
    has been moving). A run is kept only if the band's median disparity over
    the following `baseline_win` frames falls below `return_frac` x the peak,
    and if its peak is at least `jump` x the band's disparity in the frames
    immediately before and after the run: a head-pass defect has sharp edges,
    a burst of motion has shoulders.

    With `bands_even`/`bands_odd` (each field's change from its own previous
    copy, per band) and `asym` > 0, a frame is flagged only if one field's
    change is at least `asym` x the other's in the hot band. A track defect
    damages one field, which then differs from its history while the other
    field matches its own; motion, a pan over fine texture, or a whip change
    both fields alike. The larger side names the damaged field on the event.

    Events are reported with type "field" and carry the hot band index and
    frame-height fraction, like band events.
    """
    if not bands_disp:
        return []
    n_bands = len(bands_disp)
    n_frames = len(bands_disp[0])
    if n_bands < 2:
        return []

    def median(vals: list[float]) -> float:
        srt = sorted(vals)
        m = len(srt)
        if m == 0:
            return 0.0
        return srt[m // 2] if m % 2 else (srt[m // 2 - 1] + srt[m // 2]) / 2.0

    use_asym = asym > 0 and bands_even is not None and bands_odd is not None
    flagged = [False] * n_frames
    hot_band = [-1] * n_frames
    hot_val = [0.0] * n_frames
    hot_field = [""] * n_frames
    hot_asym = [0.0] * n_frames
    for f in range(1, n_frames):
        col = [bands_disp[b][f] for b in range(n_bands)]
        hb = max(range(n_bands), key=lambda b: col[b])
        others = [col[b] for b in range(n_bands) if b != hb]
        med = median(others)
        base_lo = max(0, f - baseline_win)
        baseline = median(bands_disp[hb][base_lo:f])
        if (col[hb] >= floor
                and col[hb] >= ratio * max(med, 1e-6)
                and col[hb] >= jump * max(baseline, 1e-6)):
            if use_asym:
                de, do = bands_even[hb][f], bands_odd[hb][f]
                a = max(de, do) / max(min(de, do), 1e-6)
                if a < asym:
                    continue
                hot_field[f] = "even" if de >= do else "odd"
                hot_asym[f] = a
            flagged[f] = True
            hot_band[f] = hb
            hot_val[f] = col[hb]

    events = []
    untested = 0
    f = 0
    while f < n_frames:
        if not flagged[f]:
            f += 1
            continue
        start = f
        while f < n_frames and flagged[f]:
            f += 1
        end = f - 1
        run_len = end - start + 1
        if run_len < min_frames:
            continue
        run_hot = [hot_band[k] for k in range(start, end + 1)]
        dominant = max(set(run_hot), key=run_hot.count)
        peak = max(hot_val[k] for k in range(start, end + 1))
        after_lo = end + 1
        after_hi = min(n_frames, after_lo + baseline_win)
        after_vals = bands_disp[dominant][after_lo:after_hi]
        if not after_vals:
            untested += 1        # nothing after the run to test: see above
            continue
        after_level = median(after_vals)
        if after_level > return_frac * peak:
            continue
        # Edge sharpness: a head-pass defect starts and stops within one frame,
        # because the head has left the damaged spot by its next revolution,
        # so the band's disparity in the frames immediately before and after
        # the run is ordinary. A burst of fast motion ramps up and decays over
        # several frames and fails this against its own shoulders even when
        # it clears the trailing-median gate from a quiet start.
        # Both shoulders exist: nothing is flagged at frame 0 (there is no
        # previous frame to measure against), and a run reaching the last
        # frame was just rejected as untestable.
        before = bands_disp[dominant][start - 1]
        after = bands_disp[dominant][end + 1]
        if peak < jump * max(before, after, 1e-6):
            continue
        run_fields = [hot_field[k] for k in range(start, end + 1) if hot_field[k]]
        field = max(set(run_fields), key=run_fields.count) if run_fields else ""
        events.append({
            "start_frame": start,
            "end_frame": end,
            "frame_count": run_len,
            "peak_value": peak,
            "min_value": peak,
            "peak_ydif": peak,
            "hot_band": dominant,
            "n_bands": n_bands,
            "band_frac": (dominant / n_bands, (dominant + 1) / n_bands),
            "field": field,
            "asym": max(hot_asym[k] for k in range(start, end + 1)),
            "type": "field",
            "metric": "FIELDDIFF",
        })
    if untested:
        print(f"NOTE: {untested} field-disparity run(s) reach the end of the decoded window, where "
              f"the return-to-baseline test cannot be applied; not reported. Scan a few seconds "
              f"further to judge them.", file=sys.stderr)
    return events


def band_shifts(prev_y, cur_y, shift_bands: int) -> list[float]:
    """Each band's horizontal displacement from the frame before.

    A time-base error moves a run of lines sideways without disturbing
    the field disparity the other rules measure, so nothing else here
    would see it. Bands rather than rows because the search is over
    pixels x shifts, and a band's mean column profile is quieter than
    any single row.

    Measured against the same band of the previous frame, over the
    columns every candidate shift has in common: against the band above
    it instead, the comparison is between different pictures and its
    best shift describes neither of them, and against a wrapped copy
    the right edge is matched to the left. A pan displaces every band
    alike, so what a tearing rule would look for is one band
    disagreeing with the rest of its own frame. This records the
    displacement -- positive to the right -- and judges nothing: no such
    rule is calibrated yet."""
    import numpy as np
    w = cur_y.shape[1]
    if w <= 2 * SHIFT_SEARCH + 8:
        return [0.0] * shift_bands
    rows = cur_y.shape[0] // shift_bands * shift_bands
    shape = (shift_bands, -1, w)
    cur_p = cur_y[:rows].reshape(shape).mean(axis=1)
    prev_p = prev_y[:rows].reshape(shape).mean(axis=1)
    out = []
    for b in range(shift_bands):
        a = cur_p[b][SHIFT_SEARCH:w - SHIFT_SEARCH]
        best = None
        for sh in range(-SHIFT_SEARCH, SHIFT_SEARCH + 1):
            d = float(np.abs(a - prev_p[b][SHIFT_SEARCH + sh:w - SHIFT_SEARCH + sh]).mean())
            if best is None or d < best[0]:
                best = (d, sh)
        # Reported as the band moved, not as the frame before is read:
        # positive is to the right.
        out.append(float(-best[1]))
    return out


def run_line_scan(input_file: str,
                  start_time: str | None,
                  duration: str | None,
                  fps: float,
                  width: int,
                  height: int,
                  crop_bottom: int,
                  jump: float,
                  floor: float,
                  chroma_jump: float,
                  chroma_floor: float,
                  asym: float,
                  max_lines: int,
                  use_chroma: bool,
                  persist: float = LINE_PERSIST_DEFAULT,
                  whole_floor: float = LINE_WHOLE_FLOOR_DEFAULT,
                  tjump: float = LINE_TJUMP_DEFAULT,
                  twin: int = LINE_TWIN_DEFAULT,
                  motion: float = LINE_MOTION_DEFAULT,
                  seek_offset: float = 0.0,
                  progress_interval: int = 1800,
                  summary_out: list | None = None,
                  shift_bands: int = 0,
                  relaxed_jump: float = LINE_RELAXED_JUMP_DEFAULT,
                  relaxed_asym: float = LINE_RELAXED_ASYM_DEFAULT,
                  isolation: float = LINE_ISOLATION_DEFAULT,
                  torn_tiles: int = TORN_TILES_DEFAULT) -> list[dict]:
    """
    Per-scan-line single-field dropout scan. Frames are decoded to yuv444p
    and streamed through numpy; for each frame and each line pair (row 2k
    and 2k+1, one line of each field) the intra-frame disparity |even - odd|
    is taken per plane, and each field's change against the previous frame.
    A line pair is damaged when its luma disparity is at least `jump` x the
    frame's median line disparity and `floor`, or its chroma disparity is at
    least `chroma_jump` x the chroma median and `chroma_floor` with luma at
    least twice its median (chroma only for sources that keep full vertical
    chroma resolution), one field's change is at least `asym` x the other's,
    and the damaged field changes again by at least `persist` x that amount
    against the following frame -- a dropout is gone by then, whereas at a
    cut that falls between two fields the new picture stays. Damaged line
    pairs are grouped into streaks; a frame with more than `max_lines`
    damaged pairs is left to the whole-frame detectors. Consecutive damaged
    frames form one event. Each line's disparity must also be at least
    `tjump` x that line's median over the previous `twin` frames, so an
    edge that is combed in every frame of a hand-held shot is not a
    dropout; and its damaged line must not match, within two line pairs, the
    same field of the previous or next frame (`motion`): a moving edge is
    found one line over, a dropout is found nowhere. A frame whose median
    line disparity reaches
    `whole_floor` is judged as a whole -- one field changed, the other not,
    the change not persisting -- and reported over all rows.

    A line short of `jump` or `asym` is still damaged at `relaxed_jump` and
    `relaxed_asym` when it is isolated (line_isolated): unlike its own
    field's neighbours, which agree with each other.

    With `torn_tiles`, every frame is also measured for a torn patch
    (TORN_TILES_DEFAULT) and such frames reported as "corrupt" events.

    Returns events of type "line" with rows, field and peak values, and the
    torn frames as "corrupt" events (metric "TORN").

    With `summary_out`, each frame also appends a row of per-frame figures to
    it: the median and maximum line disparity per plane, and -- when
    `shift_bands` is set -- the horizontal displacement of each band from the
    same band of the frame before, searched over +-SHIFT_SEARCH pixels. The frames are
    already decoded and in memory here, so this costs arithmetic rather than
    another pass, and it is the measurement a tearing or time-base rule would
    need. An event is a moment; these are the series behind every moment,
    which is what lets a later rule be calibrated without scanning again.
    """
    try:
        import numpy as np
    except ImportError:
        print("ERROR: --lines needs numpy (sudo apt install python3-numpy)", file=sys.stderr)
        return []
    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    if start_time:
        cmd += ["-ss", start_time]
    cmd += ["-i", input_file]
    if duration:
        cmd += ["-t", duration]
    cmd += ["-an", "-pix_fmt", "yuv444p", "-f", "rawvideo", "-"]
    frame_bytes = width * height * 3
    usable = (height - crop_bottom) // 2 * 2          # even number of rows
    pairs = usable // 2
    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errors)
    prev = cur = None
    flagged: list[tuple[int, list[tuple[int, int]], str, float, float, float]] = []
    n = 0                      # index of the frame being judged (cur)
    last_progress = 0

    history: list = []          # per-line luma disparity of the previous frames

    def judge(prev, cur, nxt, n):
        ev, od = cur[:, 0::2, :], cur[:, 1::2, :]
        disp = np.abs(ev - od).mean(axis=2)                     # (3, pairs)
        if summary_out is not None:
            row = {"frame": n,
                   "y_med": float(np.median(disp[0])), "y_max": float(disp[0].max()),
                   "u_med": float(np.median(disp[1])), "u_max": float(disp[1].max()),
                   "v_med": float(np.median(disp[2])), "v_max": float(disp[2].max())}
            if shift_bands:
                row["band_shift"] = band_shifts(prev[0], cur[0], shift_bands)
            summary_out.append(row)
        trailing = np.median(np.stack(history), axis=0) if len(history) >= 3 else None
        history.append(disp[0].copy())
        if len(history) > twin:
            del history[0]
        d_e = np.abs(ev - prev[:, 0::2, :]).mean(axis=2)
        d_o = np.abs(od - prev[:, 1::2, :]).mean(axis=2)
        med = np.median(disp, axis=1)                            # per plane
        if med[0] >= whole_floor:
            # Whole-frame single-field event: judged at frame level.
            fe, fo = float(d_e[0].mean()), float(d_o[0].mean())
            fratio = max(fe, fo) / max(min(fe, fo), 1e-6)
            if fratio >= asym:
                keep = True
                if nxt is not None:
                    n_e = float(np.abs(ev[0] - nxt[0, 0::2, :]).mean())
                    n_o = float(np.abs(od[0] - nxt[0, 1::2, :]).mean())
                    keep = (n_e if fe >= fo else n_o) >= persist * max(fe, fo)
                if keep:
                    flagged.append((n, [(0, usable - 1)], "even" if fe >= fo else "odd",
                                    float(med[0]), float(max(med[1], med[2])), fratio,
                                    "luma", (float(med[0]), float(med[1]), float(med[2]))))
            return
        relax = isolation > 0
        hit_luma = disp[0] >= max(floor, (min(jump, relaxed_jump) if relax else jump) * med[0])
        strict_luma = disp[0] >= max(floor, jump * med[0])
        hit = hit_luma
        strict = strict_luma
        if use_chroma:
            hit_c = ((disp[1] >= max(chroma_floor, chroma_jump * med[1]))
                     | (disp[2] >= max(chroma_floor, chroma_jump * med[2])))
            hit = hit | (hit_c & (disp[0] >= 2.0 * med[0]))
            strict = strict | (hit_c & (disp[0] >= 2.0 * med[0]))
        if trailing is not None:
            hit = hit & (disp[0] >= tjump * np.maximum(trailing, 1e-6))
        if not hit.any():
            return
        # Asymmetry per line pair on the plane with the larger disparity:
        # the damaged field changed against the previous frame, the other
        # did not; and the damaged field changes again against the next.
        plane = disp.argmax(axis=0)
        cols = np.arange(pairs)
        de, do = d_e[plane, cols], d_o[plane, cols]
        ratio = np.maximum(de, do) / np.maximum(np.minimum(de, do), 1e-6)
        strict = strict & hit & (ratio >= asym)
        relaxed = hit & ~strict & (ratio >= min(asym, relaxed_asym)) if relax else np.zeros_like(hit)
        hit = strict | relaxed
        damaged_change = np.where(de >= do, de, do)
        if nxt is not None and hit.any():
            n_e = np.abs(ev - nxt[:, 0::2, :]).mean(axis=2)[plane, cols]
            n_o = np.abs(od - nxt[:, 1::2, :]).mean(axis=2)[plane, cols]
            next_change = np.where(de >= do, n_e, n_o)
            hit = hit & (next_change >= persist * damaged_change)
        if motion > 0 and hit.any():
            # Vertical-motion explanation: look for the damaged line, in its
            # own field, one or two line pairs up or down in the adjacent
            # frames. Done only for the few lines still flagged.
            for k in np.flatnonzero(hit):
                pl = int(plane[k])
                fld = 0 if de[k] >= do[k] else 1
                line = cur[pl, 2 * k + fld, :]
                best = damaged_change[k]
                for other in (prev, nxt):
                    if other is None:
                        continue
                    for dy in (-2, -1, 1, 2):
                        j = k + dy
                        if 0 <= j < pairs:
                            r = float(np.abs(line - other[pl, 2 * j + fld, :]).mean())
                            if r < best:
                                best = r
                if best < motion * damaged_change[k]:
                    hit[k] = False
        # A line let through only by the relaxed limits must be isolated.
        for k in np.flatnonzero(hit & relaxed):
            fld = 0 if de[k] >= do[k] else 1
            if not line_isolated(cur[0], 2 * k + fld, isolation):
                hit[k] = False
        idx = np.flatnonzero(hit)
        if 0 < len(idx) <= max_lines:
            streaks = []
            s0 = p0 = int(idx[0])
            for k in idx[1:]:
                k = int(k)
                if k == p0 + 1:
                    p0 = k
                else:
                    streaks.append((2 * s0, 2 * p0 + 1)); s0 = p0 = k
            streaks.append((2 * s0, 2 * p0 + 1))
            k_peak = int(idx[disp[plane[idx], idx].argmax()])
            field = "even" if de[k_peak] >= do[k_peak] else "odd"
            # Which gate let this line through: the luma rule, or the chroma
            # rule that only needs luma at twice its median. The DVD side
            # decodes grey, so a chroma-led event cannot be confirmed there
            # at all -- it has to know which it is looking at.
            flagged.append((n, streaks, field, float(disp[0, k_peak]),
                            float(max(disp[1, k_peak], disp[2, k_peak])),
                            float(ratio[k_peak]),
                            "luma" if bool(hit_luma[k_peak]) else "chroma",
                            (float(med[0]), float(med[1]), float(med[2]))))

    torn_window: list = []      # (frame, tile roughness) over the frames either side
    torn_hits: list[tuple[int, int]] = []
    read = 0                    # index of the frame just read
    try:
        while True:
            buf = proc.stdout.read(frame_bytes)
            if len(buf) < frame_bytes:
                if buf:
                    raise PassFailed(f"line scan: frame {read} ended after {len(buf)} of its {frame_bytes} bytes")
                break
            arr = np.frombuffer(buf, dtype=np.uint8).reshape(3, height, width)
            nxt = arr[:, :usable, :].astype(np.int16)
            if torn_tiles:
                torn_window.append((read, tile_roughness(nxt[0])))
                if len(torn_window) == 2 * TORN_REACH + 1:
                    f, torn = torn_frame(torn_window)
                    if torn >= torn_tiles:
                        torn_hits.append((f, torn))
                    del torn_window[0]
            read += 1
            if prev is not None and cur is not None:
                judge(prev, cur, nxt, n)
                n += 1
                if n - last_progress >= progress_interval:
                    report_progress(n, fps, seek_offset)
                    last_progress = n
            elif cur is not None:
                n += 1                       # frame 0 has no previous frame to judge against
            prev, cur = cur, nxt
        if prev is not None and cur is not None:
            judge(prev, cur, None, n)        # the last frame, without the persistence test
    except BaseException:
        proc.kill()                          # stopped early: ffmpeg would block on a full pipe
        raise
    finally:
        proc.stdout.close()
        proc.wait()
    with errors:
        check_pass("line scan", proc.returncode, read, expected_frames(input_file, start_time, duration, fps), errors)

    events = []
    i = 0
    while i < len(flagged):
        j = i
        while j + 1 < len(flagged) and flagged[j + 1][0] == flagged[j][0] + 1:
            j += 1
        run = flagged[i:j + 1]
        peak = max(run, key=lambda r: r[3] + r[4])
        rows_lo = min(r[0] for f in run for r in f[1])
        rows_hi = max(r[1] for f in run for r in f[1])
        events.append({
            "start_frame": run[0][0],
            "end_frame": run[-1][0],
            "frame_count": len(run),
            "peak_value": peak[3],
            "min_value": peak[4],
            "peak_ydif": peak[3],
            "rows": (rows_lo, rows_hi),
            "streaks": peak[1],
            "field": peak[2],
            "asym": peak[5],
            "hot_band": rows_lo // max(1, ((height - crop_bottom) // 10)),
            "n_bands": 10,
            "band_frac": (rows_lo / height, (rows_hi + 1) / height),
            "plane": peak[6],
            "frame_medians": {"y": peak[7][0], "u": peak[7][1], "v": peak[7][2]},
            "type": "line",
            "metric": "LINEDIFF",
        })
        i = j + 1
    # Torn frames, consecutive ones as one event.
    i = 0
    while i < len(torn_hits):
        j = i
        while j + 1 < len(torn_hits) and torn_hits[j + 1][0] == torn_hits[j][0] + 1:
            j += 1
        run = torn_hits[i:j + 1]
        events.append({"start_frame": run[0][0], "end_frame": run[-1][0], "frame_count": len(run),
                       "peak_value": float(max(t for _, t in run)), "min_value": float(min(t for _, t in run)),
                       "type": "corrupt", "metric": "TORN"})
        i = j + 1
    events.sort(key=lambda e: e["start_frame"])
    return events


def torn_pieces(event: dict, covered_by: list[dict]) -> list[dict]:
    """A torn event less the frames `covered_by` events already cover, as the
    runs of consecutive frames left; [event] itself when none is covered."""
    covered = {f for e in covered_by for f in range(e["start_frame"], e["end_frame"] + 1)}
    frames = [f for f in range(event["start_frame"], event["end_frame"] + 1) if f not in covered]
    if len(frames) == event["frame_count"]:
        return [event]
    pieces, run = [], []
    for f in frames:
        if run and f != run[-1] + 1:
            pieces.append(run)
            run = []
        run.append(f)
    if run:
        pieces.append(run)
    return [dict(event, start_frame=p[0], end_frame=p[-1], frame_count=len(p)) for p in pieces]


def line_isolated(g, r: int, share: float) -> bool:
    """Whether line r of luma frame `g` is a line on its own: over the
    columns where it stands out from the other field's lines beside it, at
    least `share` of them has it unlike the lines two above and below in its
    own field while those two agree -- a faint dropout, not combing, which
    shifts the whole field."""
    import numpy as np
    if r < 2 or r + 2 >= g.shape[0]:
        return False
    row, up2, dn2 = g[r, 8:-8], g[r - 2, 8:-8], g[r + 2, 8:-8]
    other = np.abs(row - (g[r - 1, 8:-8] + g[r + 1, 8:-8]) // 2)
    hot = other >= max(12.0, float(np.percentile(other, 75)))
    if hot.sum() < 20:
        return False
    same = np.abs(row - (up2 + dn2) // 2)
    agree = np.abs(up2 - dn2)
    return float(((same > 12) & (same > 2 * agree))[hot].mean()) >= share


def tile_roughness(g):
    """Each line of a luma frame against the mean of the lines two above and
    below (its own field), averaged over 16-line by 88-pixel tiles."""
    import numpy as np
    rows = g.shape[0] // 16 * 16
    x = g[:rows, 8:712] if g.shape[1] >= 712 else g[:rows, : g.shape[1] // 88 * 88]
    r = np.abs(x[2:-2] - (x[:-4] + x[4:]) // 2)
    r = np.pad(r, ((2, 2), (0, 0)), mode="edge")
    return r.reshape(rows // 16, 16, x.shape[1] // 88, 88).mean(axis=(1, 3))


def torn_frame(window: list) -> tuple[int, int]:
    """(frame, torn tiles) for the middle frame of `window`, (frame, tile
    roughness) for 2 * TORN_REACH + 1 consecutive frames: tiles TORN_JUMP
    times rougher, and TORN_LEVEL levels rougher, than the cleanest frame on
    each side."""
    import numpy as np
    k = TORN_REACH
    f, cur = window[k]
    before = np.min(np.stack([w[1] for w in window[:k]]), axis=0)
    after = np.min(np.stack([w[1] for w in window[k + 1:]]), axis=0)
    ref = np.maximum(before, after)
    return f, int(((cur >= TORN_JUMP * np.maximum(ref, 2.0)) & (cur - ref >= TORN_LEVEL)).sum())


def cluster_by_gap(events: list[dict], gap_frames: int) -> list[dict]:
    """Group events (sorted by start_frame) whose gaps are at most gap_frames
    into clusters. Returns one dict per cluster: first/last frame, count,
    the index of its strongest event, and the row extent. A dense stretch of
    hairline dropouts -- a bad patch of tape -- is one finding, not one
    finding per line; an isolated event is the one to look at on its own."""
    clusters = []
    for i, ev in enumerate(events):
        if clusters and ev["start_frame"] - clusters[-1]["end_frame"] <= gap_frames:
            c = clusters[-1]
            c["end_frame"] = max(c["end_frame"], ev["end_frame"])
            c["members"].append(i)
            if ev["peak_value"] > events[c["peak_index"]]["peak_value"]:
                c["peak_index"] = i
            if ev.get("rows"):
                c["rows"] = (min(c["rows"][0], ev["rows"][0]), max(c["rows"][1], ev["rows"][1]))
        else:
            clusters.append({"start_frame": ev["start_frame"], "end_frame": ev["end_frame"],
                             "members": [i], "peak_index": i,
                             "rows": tuple(ev["rows"]) if ev.get("rows") else None})
    return clusters


# ---------------------------------------------------------------------------
# View-script cluster grouping
# ---------------------------------------------------------------------------
def cluster_events_for_viewing(
        events: list[dict],
        seek_offset: float,
        fps: float,
        cluster_window: float,
        lead_in: float,
        lead_out: float,
) -> list[dict]:
    """
    Group nearby events into viewing clips to avoid redundant overlapping
    playback when many events cluster on a section of degraded tape.

    Events whose start times are within cluster_window seconds of the
    previous event's end time are merged into a single clip.  The clip
    starts lead_in seconds before the first event and ends lead_out seconds
    after the last event.

    Returns a list of clip descriptors, each containing:
        seek_ts   : HH:MM:SS seek timestamp for view_dropout.sh
        duration  : clip duration in seconds (float)
        mid_ts    : HH:MM:SS timestamp of the cluster mid-point (for
                    orientation while stepping frame-by-frame)
        event_count: number of constituent events
        summary   : one-line human-readable description
        events    : list of the constituent event dicts
    """
    if not events:
        return []

    clips = []
    cluster_events = [events[0]]

    for ev in events[1:]:
        # Time of previous cluster's last event end
        prev_end_frame = cluster_events[-1]["end_frame"]
        prev_end_sec = seek_offset + prev_end_frame / fps
        cur_start_sec = seek_offset + ev["start_frame"] / fps

        if cur_start_sec - prev_end_sec <= cluster_window:
            # Within window: extend current cluster
            cluster_events.append(ev)
        else:
            # Gap too large: finalise current cluster and start a new one
            clips.append(_make_clip(cluster_events, seek_offset, fps,
                                    lead_in, lead_out))
            cluster_events = [ev]

    # Finalise last cluster
    clips.append(_make_clip(cluster_events, seek_offset, fps, lead_in, lead_out))
    return clips


def _make_clip(cluster: list[dict],
               seek_offset: float,
               fps: float,
               lead_in: float,
               lead_out: float) -> dict:
    """
    Build a single viewing-clip descriptor from a cluster of events.

    The seek point is clamped to 0 so we never seek before file start.
    """
    first_start_sec = seek_offset + cluster[0]["start_frame"] / fps
    last_end_sec = seek_offset + cluster[-1]["end_frame"] / fps

    clip_start = max(0.0, first_start_sec - lead_in)
    clip_end = last_end_sec + lead_out
    duration = clip_end - clip_start

    # Mid-point of the entire cluster span (useful for frame-stepping)
    mid_sec = (first_start_sec + last_end_sec) / 2.0
    mid_h = int(mid_sec // 3600)
    mid_m = int((mid_sec % 3600) // 60)
    mid_s = mid_sec % 60
    mid_ts = f"{mid_h:02d}:{mid_m:02d}:{mid_s:06.3f}"

    # Seek timestamp as HH:MM:SS (no ms) for view_dropout.sh
    seek_h = int(clip_start // 3600)
    seek_m = int((clip_start % 3600) // 60)
    seek_s = int(clip_start % 60)
    seek_ts = f"{seek_h:02d}:{seek_m:02d}:{seek_s:02d}"

    # Summarise event types in the cluster
    type_counts: dict[str, int] = {}
    for ev in cluster:
        type_counts[ev["type"]] = type_counts.get(ev["type"], 0) + 1
    type_summary = ", ".join(f"{v}×{k}" for k, v in sorted(type_counts.items()))

    if len(cluster) == 1:
        ev = cluster[0]
        if ev["type"] == "flash+blank":
            summary = "brief flash then blank/blue screen -- signal loss"
        elif ev["type"] == "blank":
            summary = "blank/dark frames -- possible signal loss or tape gap"
        elif ev["type"] == "corrupt":
            summary = (f"multi-frame corruption -- {ev['frame_count']} frames "
                       f"peak YDIF={ev['peak_ydif']:.1f} -- DV error concealment")
        elif ev["type"] == "band":
            lo, hi = ev["band_frac"]
            summary = (f"horizontal-band defect in band {ev['hot_band'] + 1}/"
                       f"{ev['n_bands']} (~{lo * 100:.0f}-{hi * 100:.0f}% down "
                       f"the frame) peak band YDIF={ev['peak_ydif']:.1f}")
        elif ev["type"] == "line":
            lo, hi = ev["rows"]
            summary = (f"single-field dropout line(s) rows {lo}-{hi} ({ev.get('field') or '?'} field) "
                       f"luma disparity {ev['peak_value']:.1f}, chroma {ev['min_value']:.1f}")
        elif ev["type"] == "field":
            lo, hi = ev["band_frac"]
            summary = (f"single-field dropout ({ev.get('field') or 'field ?'} lines) "
                       f"in band {ev['hot_band'] + 1}/{ev['n_bands']} "
                       f"(~{lo * 100:.0f}-{hi * 100:.0f}% down the frame) "
                       f"peak field disparity={ev['peak_ydif']:.1f}")
        else:
            summary = f"single corrupt frame -- YAVG={ev['peak_value']:.1f}"
    else:
        summary = (f"{len(cluster)} clustered events ({type_summary}) "
                   f"spanning {last_end_sec - first_start_sec:.1f}s")

    return {
        "seek_ts": seek_ts,
        "duration": duration,
        "mid_ts": mid_ts,
        "event_count": len(cluster),
        "summary": summary,
        "events": cluster,
    }


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def require_tools(*tools):
    """Fail with an actionable message rather than a traceback from subprocess."""
    missing = [t for t in tools if shutil.which(t) is None]
    if missing:
        print(f"[ERROR] Required command(s) not found: {', '.join(missing)}",
              file=sys.stderr)
        raise SystemExit(1)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Detect dropout events in DV/MKV video files via signalstats.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("input", help="Input video file (.dv or .mkv)")
    parser.add_argument("-f", "--flash-threshold", type=float,
                        default=FLASH_THRESHOLD_DEFAULT,
                        help=f"YAVG flash threshold (default: {FLASH_THRESHOLD_DEFAULT})")
    parser.add_argument("-b", "--blank-threshold", type=float,
                        default=BLANK_THRESHOLD_DEFAULT,
                        help=f"YAVG blank threshold (default: {BLANK_THRESHOLD_DEFAULT})")
    parser.add_argument("-m", "--min-event-frames", type=int,
                        default=MIN_EVENT_FRAMES_DEFAULT,
                        help=f"Min frames for YAVG event (default: {MIN_EVENT_FRAMES_DEFAULT})")
    parser.add_argument("-g", "--merge-gap", type=int,
                        default=MERGE_GAP_DEFAULT,
                        help=f"Merge gap for YAVG events (default: {MERGE_GAP_DEFAULT})")
    parser.add_argument("--max-flash-frames", type=int,
                        default=MAX_FLASH_FRAMES_DEFAULT,
                        help=f"Max flash frames in a YAVG event before the flash "
                             f"component is suppressed (sustained bright content "
                             f"vs genuine FM overload) (default: {MAX_FLASH_FRAMES_DEFAULT})")

    parser.add_argument("-y", "--ydif-threshold", type=float,
                        default=YDIF_THRESHOLD_DEFAULT,
                        help=f"YDIF spike threshold (default: {YDIF_THRESHOLD_DEFAULT})")
    parser.add_argument("--yavg-dev-min", type=float,
                        default=YAVG_DEV_MIN_DEFAULT,
                        help=f"Min YAVG deviation from neighbours for spike (default: {YAVG_DEV_MIN_DEFAULT})")
    parser.add_argument("--ydif-run-min-frames", type=int,
                        default=YDIF_RUN_MIN_FRAMES_DEFAULT,
                        help=f"Min consecutive high-YDIF frames to report as a "
                             f"corrupt event (default: {YDIF_RUN_MIN_FRAMES_DEFAULT})")
    parser.add_argument("--ydif-run-peak-min", type=float,
                        default=YDIF_RUN_PEAK_MIN_DEFAULT,
                        help=f"Min peak YDIF within a corrupt run; suppresses "
                             f"camera-motion false positives whose YDIF stays "
                             f"near threshold (default: {YDIF_RUN_PEAK_MIN_DEFAULT})")
    parser.add_argument("--ydif-run-yavg-stdev-min", type=float,
                        default=YDIF_RUN_YAVG_STDEV_MIN_DEFAULT,
                        help=f"Min YAVG stdev within a corrupt run; suppresses "
                             f"smooth-motion false positives with stable luma "
                             f"(default: {YDIF_RUN_YAVG_STDEV_MIN_DEFAULT})")
    parser.add_argument("--rows", type=int, default=ROW_BANDS_DEFAULT,
                        help=f"Enable row-band spatial detector with this many "
                             f"horizontal bands (0 = disabled). Catches Hi8 "
                             f"horizontal dropout streaks frame-mean metrics "
                             f"miss, using a spatial gate (--row-ratio) plus a "
                             f"temporal gate (--row-jump). Adds a separate decode "
                             f"pass. (default: {ROW_BANDS_DEFAULT})")
    parser.add_argument("--row-crop-bottom", type=int,
                        default=ROW_CROP_BOTTOM_DEFAULT,
                        help=f"Lines excluded from frame bottom before banding "
                             f"(head-switching noise) (default: {ROW_CROP_BOTTOM_DEFAULT})")
    parser.add_argument("--row-ratio", type=float, default=ROW_RATIO_DEFAULT,
                        help=f"Row-band spatial gate: hot band YDIF must be >= "
                             f"this x the median of the other bands in the same "
                             f"frame (rejects full-frame flashes) "
                             f"(default: {ROW_RATIO_DEFAULT})")
    parser.add_argument("--row-floor", type=float, default=ROW_FLOOR_DEFAULT,
                        help=f"Row-band: hot band YDIF must be at least this "
                             f"absolute value (default: {ROW_FLOOR_DEFAULT})")
    parser.add_argument("--row-jump", type=float, default=ROW_JUMP_DEFAULT,
                        help=f"Row-band temporal gate: hot band YDIF must be >= "
                             f"this x its own trailing-median baseline (rejects "
                             f"sustained motion) (default: {ROW_JUMP_DEFAULT})")
    parser.add_argument("--row-baseline-win", type=int,
                        default=ROW_BASELINE_WIN_DEFAULT,
                        help=f"Row-band: trailing frames used for the temporal "
                             f"baseline (default: {ROW_BASELINE_WIN_DEFAULT})")
    parser.add_argument("--row-return-frac", type=float,
                        default=ROW_RETURN_FRAC_DEFAULT,
                        help=f"Row-band: after a run, the hot band's median over "
                             f"the next baseline_win frames must fall below this "
                             f"fraction of the run peak, else it is treated as "
                             f"sustained motion and rejected "
                             f"(default: {ROW_RETURN_FRAC_DEFAULT})")
    parser.add_argument("--row-spatial", action="store_true",
                        default=ROW_SPATIAL_DEFAULT,
                        help="Row-band: add a sobel edge-energy pass (a second "
                             "decode) and require the hot band's edge energy to "
                             "spike too. Separates blocky corruption from smooth "
                             "single-frame motion. Calibrate with --row-spatial "
                             "--row-dump before a full run.")
    parser.add_argument("--row-spatial-jump", type=float,
                        default=ROW_SPATIAL_JUMP_DEFAULT,
                        help=f"Row-band spatial gate: hot band edge energy must "
                             f"be >= this x its own trailing-median baseline "
                             f"(default: {ROW_SPATIAL_JUMP_DEFAULT})")
    parser.add_argument("--row-min-frames", type=int,
                        default=ROW_MIN_FRAMES_DEFAULT,
                        help=f"Row-band: min consecutive flagged frames to "
                             f"report (default: {ROW_MIN_FRAMES_DEFAULT})")
    parser.add_argument("--row-dump", action="store_true",
                        help="Diagnostic: run only the row-band pass and print a "
                             "per-frame per-band YDIF table (hot band, median of "
                             "others, spatial ratio, hot-band baseline, temporal "
                             "jump ratio) to stdout, then exit. Use to calibrate "
                             "--row-floor, --row-ratio, and --row-jump.")
    parser.add_argument("--field-bands", type=int, default=FIELD_BANDS_DEFAULT,
                        metavar="N",
                        help=f"Enable the field-disparity detector with this "
                             f"many horizontal bands (default: "
                             f"{FIELD_BANDS_DEFAULT} = off). Flags a band "
                             f"whose even and odd lines suddenly disagree -- "
                             f"a defect in one head pass -- while motion, "
                             f"which separates the fields steadily, is not "
                             f"flagged. Separate decode pass; shares "
                             f"--row-crop-bottom.")
    parser.add_argument("--field-ratio", type=float, default=FIELD_RATIO_DEFAULT,
                        help=f"Spatial gate: hot band disparity >= this x the "
                             f"median of the other bands (default: "
                             f"{FIELD_RATIO_DEFAULT})")
    parser.add_argument("--field-floor", type=float, default=FIELD_FLOOR_DEFAULT,
                        help=f"Hot band disparity must be at least this "
                             f"(default: {FIELD_FLOOR_DEFAULT})")
    parser.add_argument("--field-jump", type=float, default=FIELD_JUMP_DEFAULT,
                        help=f"Temporal gate: hot band disparity >= this x its "
                             f"own trailing median (default: "
                             f"{FIELD_JUMP_DEFAULT})")
    parser.add_argument("--field-baseline-win", type=int,
                        default=FIELD_BASELINE_WIN_DEFAULT,
                        help=f"Trailing-median window in frames for the "
                             f"temporal gate and the after-return test "
                             f"(default: {FIELD_BASELINE_WIN_DEFAULT})")
    parser.add_argument("--field-return-frac", type=float,
                        default=FIELD_RETURN_FRAC_DEFAULT,
                        help=f"After a run the band's median disparity must "
                             f"fall below this x the run peak (default: "
                             f"{FIELD_RETURN_FRAC_DEFAULT})")
    parser.add_argument("--field-min-frames", type=int,
                        default=FIELD_MIN_FRAMES_DEFAULT,
                        help=f"Minimum run length in frames (default: "
                             f"{FIELD_MIN_FRAMES_DEFAULT})")
    parser.add_argument("--field-asym", type=float, default=FIELD_ASYM_DEFAULT,
                        help=f"One field's change from its previous copy must be "
                             f"this x the other field's in the hot band; 0 "
                             f"disables (default: {FIELD_ASYM_DEFAULT})")
    parser.add_argument("--lines", action="store_true",
                        help="Enable the per-scan-line single-field dropout detector "
                             "(numpy): a line pair whose two fields disagree far "
                             "more than the frame's other lines, in luma or -- for "
                             "4:1:1/4:2:2 sources -- chroma, with one field changed "
                             "against the previous frame and the other not. Finds "
                             "the one- and two-line dropouts a band mean dilutes.")
    parser.add_argument("--line-jump", type=float, default=LINE_JUMP_DEFAULT,
                        help=f"luma line disparity >= this x the frame's line median "
                             f"(default: {LINE_JUMP_DEFAULT})")
    parser.add_argument("--line-floor", type=float, default=LINE_FLOOR_DEFAULT,
                        help=f"and at least this (default: {LINE_FLOOR_DEFAULT})")
    parser.add_argument("--line-chroma-jump", type=float, default=LINE_CHROMA_JUMP_DEFAULT,
                        help=f"or chroma line disparity >= this x its median "
                             f"(default: {LINE_CHROMA_JUMP_DEFAULT})")
    parser.add_argument("--line-chroma-floor", type=float, default=LINE_CHROMA_FLOOR_DEFAULT,
                        help=f"and at least this (default: {LINE_CHROMA_FLOOR_DEFAULT})")
    parser.add_argument("--line-asym", type=float, default=LINE_ASYM_DEFAULT,
                        help=f"one field's change vs the previous frame >= this x the "
                             f"other's (default: {LINE_ASYM_DEFAULT})")
    parser.add_argument("--line-persist", type=float, default=LINE_PERSIST_DEFAULT,
                        help=f"the damaged field must change again against the next "
                             f"frame by at least this x its change from the previous "
                             f"(default: {LINE_PERSIST_DEFAULT}); 0 disables")
    parser.add_argument("--line-tjump", type=float, default=LINE_TJUMP_DEFAULT,
                        help=f"a line's disparity must be this x the same line's median "
                             f"over the previous --line-twin frames (default: {LINE_TJUMP_DEFAULT})")
    parser.add_argument("--line-twin", type=int, default=LINE_TWIN_DEFAULT,
                        help=f"frames in that trailing window (default: {LINE_TWIN_DEFAULT})")
    parser.add_argument("--line-motion", type=float, default=LINE_MOTION_DEFAULT,
                        help=f"the damaged line's best match within two line pairs in the "
                             f"same field of the adjacent frames must still differ by this "
                             f"x its change (default: {LINE_MOTION_DEFAULT}); 0 disables")
    parser.add_argument("--line-relaxed-jump", type=float, default=LINE_RELAXED_JUMP_DEFAULT,
                        help=f"--line-jump for a line on its own (default: {LINE_RELAXED_JUMP_DEFAULT})")
    parser.add_argument("--line-relaxed-asym", type=float, default=LINE_RELAXED_ASYM_DEFAULT,
                        help=f"--line-asym for a line on its own (default: {LINE_RELAXED_ASYM_DEFAULT})")
    parser.add_argument("--line-isolation", type=float, default=LINE_ISOLATION_DEFAULT,
                        help=f"share of a line's standing-out columns where it is unlike its own "
                             f"field's neighbours, for the relaxed limits (default: "
                             f"{LINE_ISOLATION_DEFAULT}); 0 disables them")
    parser.add_argument("--torn-tiles", type=int, default=TORN_TILES_DEFAULT,
                        help=f"torn 16x88 tiles that make a torn frame, reported as corrupt "
                             f"(default: {TORN_TILES_DEFAULT}); 0 disables")
    parser.add_argument("--line-whole-floor", type=float, default=LINE_WHOLE_FLOOR_DEFAULT,
                        help=f"a frame whose median line disparity reaches this is judged "
                             f"as a whole-frame single-field event (default: "
                             f"{LINE_WHOLE_FLOOR_DEFAULT})")
    parser.add_argument("--line-max-lines", type=int, default=LINE_MAX_LINES_DEFAULT,
                        help=f"more damaged line pairs than this in a frame is a "
                             f"whole-frame event, not reported here (default: "
                             f"{LINE_MAX_LINES_DEFAULT})")
    parser.add_argument("--field-dump", action="store_true",
                        help="Diagnostic: run only the field-disparity pass "
                             "and print per-frame per-band values with the "
                             "hot band's baseline and jump ratio, then exit.")
    parser.add_argument("--no-ydif", action="store_true",
                        help="Disable YDIF spike detection")
    parser.add_argument("--no-yavg", action="store_true",
                        help="Disable YAVG blank/flash detection")
    parser.add_argument("-s", "--start-time", default=None,
                        help="Seek to timestamp before scanning (e.g. 01:56:00)")
    parser.add_argument("-d", "--duration", default=None,
                        help="Duration to scan (e.g. 00:10:00); mutually "
                             "exclusive with --end-time")
    parser.add_argument("-e", "--end-time", default=None,
                        help="Scan until this timestamp (e.g. 01:46:00); "
                             "mutually exclusive with --duration")
    parser.add_argument("-v", "--verbose", action="store_true",
                        help="Print per-frame values for each event")
    parser.add_argument("--series", metavar="DIR",
                        help="write every per-frame series the passes compute to DIR as gzipped "
                             "TSV, alongside the events: the frame metrics (all 28 signalstats "
                             "figures, idet's repeated fields and field order, scene-change "
                             "scores, per-frame plane checksums), the line scan's per-frame "
                             "summaries and per-band horizontal displacement, the row-band and "
                             "field-band series, the audio figures and the DV recording times. "
                             "An event says a moment was odd; these say what every moment "
                             "measured, so a later question can be answered without scanning "
                             "the tape again")
    parser.add_argument("--audio", action="store_true",
                        help="measure the audio as well (level, dynamics, clipping, channel "
                             "balance, spectral shape, mutes); needs --series to keep it")
    parser.add_argument("--ffmpeg", default="ffmpeg", metavar="PATH",
                        help="ffmpeg to use for the audio pass: aspectralstats (spectral shape) "
                             "needs a build newer than 4.4, and is done without if absent "
                             "(default: ffmpeg)")
    parser.add_argument("--events-json", metavar="FILE",
                        help="Write the detected events to FILE as JSON (absolute "
                             "seconds, frames, type, band and field where known) "
                             "for judge_dropouts.py; written even "
                             "when no events are found.")
    parser.add_argument("--no-view-script", action="store_true",
                        help="Suppress view script generation")
    parser.add_argument("--progress-every", metavar="SECONDS", type=positive_seconds, default=60.0,
                        help="Print a progress line to stderr each time a pass has read "
                             "another SECONDS of the file (default 60).")
    parser.add_argument("--view-script-dir", default=None,
                        help="Directory for view script (default: same as input file)")
    parser.add_argument("--force-view-script", action="store_true",
                        help="Replace an existing generated view script")
    parser.add_argument("--view-dropout-script",
                        default=str(pathlib.Path(__file__).parent / "view_dropout.sh"),
                        help="Path to view_dropout.sh (default: same dir as this script)")
    parser.add_argument("--cluster-window", type=float,
                        default=CLUSTER_WINDOW_DEFAULT,
                        help=f"Cluster events within this many seconds into one clip "
                             f"(default: {CLUSTER_WINDOW_DEFAULT})")
    parser.add_argument("--view-lead-in", type=float,
                        default=VIEW_LEAD_IN_DEFAULT,
                        help=f"Seconds of context before each clip (default: {VIEW_LEAD_IN_DEFAULT})")
    parser.add_argument("--view-lead-out", type=float,
                        default=VIEW_LEAD_OUT_DEFAULT,
                        help=f"Seconds of context after each clip (default: {VIEW_LEAD_OUT_DEFAULT})")
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    require_tools("ffmpeg", "ffprobe")

    # Resolve the scan window.  --duration and --end-time are mutually
    # exclusive; --end-time is converted to a duration (end - start) for
    # ffmpeg's -t.  scan_duration is passed to every decode pass.
    if args.duration and args.end_time:
        parser.error("--duration and --end-time are mutually exclusive")
    if args.audio and not args.series:
        # There is nowhere to put the audio figures without it, and a pass
        # that runs and is thrown away is worse than one that is refused.
        parser.error("--audio needs --series DIR to write the figures to")
    scan_duration = args.duration
    if args.end_time:
        start_sec = parse_seek_seconds(args.start_time) if args.start_time else 0.0
        end_sec = parse_seek_seconds(args.end_time)
        if end_sec <= start_sec:
            parser.error(f"--end-time ({args.end_time}) must be after "
                         f"--start-time ({args.start_time or '00:00:00'})")
        scan_duration = f"{end_sec - start_sec:.3f}"

    print(f"Scanning: {args.input}", file=sys.stderr)
    if args.start_time:
        print(f"  Start:    {args.start_time}", file=sys.stderr)
    if args.end_time:
        print(f"  End:      {args.end_time}", file=sys.stderr)
    if scan_duration:
        print(f"  Duration: {scan_duration}", file=sys.stderr)
    if not args.no_yavg:
        print(f"  Flash threshold:    YAVG > {args.flash_threshold}", file=sys.stderr)
        print(f"  Blank threshold:    YAVG < {args.blank_threshold}", file=sys.stderr)
        print(f"  Min event frames:   {args.min_event_frames}", file=sys.stderr)
        print(f"  Merge gap:          {args.merge_gap} frames", file=sys.stderr)
    if not args.no_ydif:
        print(f"  YDIF spike threshold: {args.ydif_threshold}", file=sys.stderr)
    print("", file=sys.stderr)

    seek_offset = parse_seek_seconds(args.start_time) if args.start_time else 0.0

    # Probe FPS before the signalstats pass so timestamps are correct for
    # both 29.97 fps DV files and 60 fps MKV files from the enhancement
    # pipeline.
    fps = probe_fps(args.input)
    print(f"Detected frame rate: {fps:.4f} fps", file=sys.stderr)
    # A malformed raw DV stops here. The frames a pass reads are also what each
    # progress line measures against: counted from a raw DV's size, otherwise
    # from the span asked for or the file's own duration.
    global PROGRESS_TOTAL_FRAMES
    total = expected_frames(args.input, args.start_time, scan_duration, fps)
    if total is None:
        try:
            span = parse_seek_seconds(scan_duration) if scan_duration else float(subprocess.run(
                ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", args.input],
                capture_output=True, text=True).stdout.strip()) - seek_offset
            total = round(span * fps) if span > 0 else None
        except ValueError:
            total = None
    PROGRESS_TOTAL_FRAMES = total
    progress = max(1, round(args.progress_every * fps))

    print("Running ffmpeg signalstats (this may take a while)...", file=sys.stderr)
    bands_ydif = bands_sp = fd = None      # filled by whichever passes run below
    yavg, ydif = run_signalstats(args.input, args.start_time, scan_duration,
                                 fps=fps, seek_offset=seek_offset, progress_interval=progress)

    if not yavg:
        print("ERROR: No data extracted. Check input file and ffmpeg.", file=sys.stderr)
        return 1

    print(f"Extracted {len(yavg)} frames.", file=sys.stderr)

    # Collect events from enabled detectors
    yavg_events = []
    if not args.no_yavg:
        yavg_events = detect_yavg_events(yavg, args.flash_threshold,
                                         args.blank_threshold,
                                         args.min_event_frames, args.merge_gap,
                                         args.max_flash_frames)

    ydif_events = []
    if not args.no_ydif:
        raw_spikes = detect_ydif_spikes(ydif, yavg, args.ydif_threshold,
                                        args.yavg_dev_min)
        raw_runs = detect_ydif_runs(ydif, yavg, args.ydif_threshold,
                                    args.ydif_run_min_frames,
                                    args.ydif_run_peak_min,
                                    args.ydif_run_yavg_stdev_min)
        # Suppress spikes and runs that fall within or immediately adjacent
        # to a YAVG event -- those transitions are already captured by the
        # YAVG detector and would otherwise appear as duplicate entries.
        yavg_ranges = [(e["start_frame"] - 1, e["end_frame"] + 1)
                       for e in yavg_events]
        for spike in raw_spikes:
            f = spike["start_frame"]
            if not any(lo <= f <= hi for lo, hi in yavg_ranges):
                ydif_events.append(spike)
        for run in raw_runs:
            f = run["start_frame"]
            if not any(lo <= f <= hi for lo, hi in yavg_ranges):
                ydif_events.append(run)

    # Diagnostic: per-band YDIF dump for calibrating the row-band detector.
    if args.field_dump:
        if not args.field_bands or args.field_bands < 2:
            print("ERROR: --field-dump requires --field-bands >= 2", file=sys.stderr)
            return 1
        width, height = probe_dimensions(args.input)
        usable_h = max(0, height - args.row_crop_bottom)
        band_h = usable_h // args.field_bands
        print(f"Field-disparity dump: {args.field_bands} bands of {band_h} lines "
              f"(bottom {args.row_crop_bottom} excluded)...", file=sys.stderr)
        fd = run_field_disparity_bands(args.input, args.start_time,
                                       scan_duration, width, height,
                                       band_h, args.field_bands,
                                       fps=fps, seek_offset=seek_offset, progress_interval=progress)
        if not fd:
            return 1
        bands_disp, bands_even, bands_odd = fd["intra"], fd["even"], fd["odd"]

        def _fmedian(vals):
            srt = sorted(vals)
            m = len(srt)
            if m == 0:
                return 0.0
            return srt[m // 2] if m % 2 else (srt[m // 2 - 1] + srt[m // 2]) / 2.0

        nb = len(bands_disp)
        nf = len(bands_disp[0])
        print("    frame  t=timestamp  " + "".join(f"b{b:<6d}" for b in range(nb))
              + "  hot  med_oth   ratio    base    jump   dEven    dOdd    asym")
        for fr in range(nf):
            col = [bands_disp[b][fr] for b in range(nb)]
            hb = max(range(nb), key=lambda b: col[b])
            mo = _fmedian([col[b] for b in range(nb) if b != hb])
            base_lo = max(0, fr - args.field_baseline_win)
            base = _fmedian(bands_disp[hb][base_lo:fr]) if fr > 0 else 0.0
            de, do = bands_even[hb][fr], bands_odd[hb][fr]
            ts = abs_timestamp(seek_offset, fr, fps)
            print(f"    {fr:5d}  t={ts}  " + "".join(f"{v:<7.1f}" for v in col)
                  + f"  b{hb}  {mo:6.1f}  {col[hb] / max(mo, 1e-6):6.1f}  "
                    f"{base:6.1f}  {col[hb] / max(base, 1e-6):6.1f}  "
                    f"{de:6.1f}  {do:6.1f}  {max(de, do) / max(min(de, do), 1e-6):6.1f}")
        return 0

    if args.row_dump:
        if not args.rows or args.rows < 2:
            print("ERROR: --row-dump requires --rows >= 2", file=sys.stderr)
            return 1
        width, height = probe_dimensions(args.input)
        usable_h = max(0, height - args.row_crop_bottom)
        band_h = usable_h // args.rows
        print(f"Row-band dump: {args.rows} bands of {band_h} lines "
              f"(bottom {args.row_crop_bottom} excluded)...", file=sys.stderr)
        bands_ydif = run_signalstats_bands(args.input, args.start_time,
                                           scan_duration, width, band_h,
                                           args.rows, fps=fps,
                                           seek_offset=seek_offset, progress_interval=progress)
        if not bands_ydif:
            return 1
        # Optional spatial (sobel edge-energy) pass for calibrating --row-spatial.
        bands_sp = None
        if args.row_spatial:
            print("Row-band dump: adding sobel edge-energy pass...",
                  file=sys.stderr)
            bands_sp = run_sobel_bands(args.input, args.start_time,
                                       scan_duration, width, band_h,
                                       args.rows, fps=fps,
                                       seek_offset=seek_offset, progress_interval=progress)
            if not bands_sp:
                bands_sp = None
        nb = len(bands_ydif)
        nf = len(bands_ydif[0])
        if bands_sp is not None:
            nf = min(nf, len(bands_sp[0]))

        def _median(vals):
            s = sorted(vals)
            m = len(s)
            if m == 0:
                return 0.0
            return s[m // 2] if m % 2 else (s[m // 2 - 1] + s[m // 2]) / 2.0

        hdr = "    frame  t=timestamp  " + "".join(f"b{b:<6d}" for b in range(nb))
        hdr += "  hot  med_oth   ratio    base    jump"
        if bands_sp is not None:
            hdr += "    sp   sp_base  sp_jmp"
        print(hdr)
        for fr in range(1, nf):  # frame 0 YDIF is 0
            col = [bands_ydif[b][fr] for b in range(nb)]
            hb = max(range(nb), key=lambda b: col[b])
            others = sorted(col[b] for b in range(nb) if b != hb)
            mo = others[len(others) // 2] if len(others) % 2 else \
                (others[len(others) // 2 - 1] + others[len(others) // 2]) / 2.0
            ratio = col[hb] / max(mo, 1e-6)
            # Hot-band trailing baseline and temporal jump ratio (same window
            # and definition the detector's temporal gate uses).
            base_lo = max(0, fr - args.row_baseline_win)
            base = _median(bands_ydif[hb][base_lo:fr])
            jump = col[hb] / max(base, 1e-6)
            ts = abs_timestamp(seek_offset, fr, fps)
            cells = "".join(f"{v:<7.1f}" for v in col)
            line = (f"    {fr:5d}  t={ts}  {cells}  b{hb}  {mo:6.1f}  "
                    f"{ratio:6.1f}  {base:6.1f}  {jump:6.1f}")
            if bands_sp is not None:
                # Edge energy of the SAME (YDIF-hot) band, with its own
                # trailing baseline and spatial jump ratio.
                sp = bands_sp[hb][fr]
                sp_base = _median(bands_sp[hb][base_lo:fr])
                sp_jmp = sp / max(sp_base, 1e-6)
                line += f"  {sp:6.1f}  {sp_base:6.1f}  {sp_jmp:6.1f}"
            print(line)
        return 0

    # Optional row-band spatial pass (separate decode; opt-in via --rows).
    band_events = []
    if args.rows and args.rows >= 2:
        width, height = probe_dimensions(args.input)
        usable_h = max(0, height - args.row_crop_bottom)
        band_h = usable_h // args.rows
        if band_h < 2:
            print(f"WARNING: --rows {args.rows} too large for height {height}; "
                  f"skipping row-band pass", file=sys.stderr)
        else:
            print(f"Running row-band signalstats: {args.rows} bands of "
                  f"{band_h} lines (bottom {args.row_crop_bottom} excluded)...",
                  file=sys.stderr)
            bands_ydif = run_signalstats_bands(args.input, args.start_time,
                                               scan_duration, width, band_h,
                                               args.rows, fps=fps,
                                               seek_offset=seek_offset, progress_interval=progress)
            # Optional second decode: per-band sobel edge energy for the
            # spatial gate.  Aligned to the YDIF series by truncation in the
            # detector (both are frame-indexed from the same seek point).
            bands_sp = None
            if args.row_spatial:
                print(f"Running row-band sobel (edge energy): {args.rows} bands "
                      f"of {band_h} lines...", file=sys.stderr)
                bands_sp = run_sobel_bands(args.input, args.start_time,
                                           scan_duration, width, band_h,
                                           args.rows, fps=fps,
                                           seek_offset=seek_offset, progress_interval=progress)
                if bands_sp:
                    n = min(len(bands_ydif[0]), len(bands_sp[0]))
                    bands_ydif = [s[:n] for s in bands_ydif]
                    bands_sp = [s[:n] for s in bands_sp]
                else:
                    print("WARNING: sobel pass produced no data; spatial gate "
                          "disabled for this run", file=sys.stderr)
                    bands_sp = None
            raw_bands = detect_row_band_events(
                bands_ydif, args.row_ratio, args.row_floor,
                args.row_min_frames, args.row_jump, args.row_baseline_win,
                args.row_return_frac,
                bands_spatial=bands_sp,
                spatial_jump=(args.row_spatial_jump if bands_sp else 0.0))
            # Suppress band events overlapping events already found by the
            # frame-mean detectors -- those are the same physical defect.
            existing = [(e["start_frame"] - 1, e["end_frame"] + 1)
                        for e in (yavg_events + ydif_events)]
            for be in raw_bands:
                f = be["start_frame"]
                if not any(lo <= f <= hi for lo, hi in existing):
                    band_events.append(be)

    # Optional field-disparity pass (separate decode; opt-in via
    # --field-bands). A field event that coincides with a row-band event is
    # the same defect seen by the more specific measurement, so it replaces
    # the band event; one coinciding with a whole-frame event is dropped,
    # because that class (flash, blank, corruption) is not single-field.
    field_events = []
    if args.field_bands and args.field_bands >= 2:
        width, height = probe_dimensions(args.input)
        usable_h = max(0, height - args.row_crop_bottom)
        band_h = usable_h // args.field_bands
        if band_h < 4:
            print(f"WARNING: --field-bands {args.field_bands} too large for "
                  f"height {height}; skipping field-disparity pass", file=sys.stderr)
        else:
            print(f"Running field-disparity pass: {args.field_bands} bands of "
                  f"{band_h} lines (bottom {args.row_crop_bottom} excluded)...",
                  file=sys.stderr)
            fd = run_field_disparity_bands(
                args.input, args.start_time, scan_duration, width, height,
                band_h, args.field_bands, fps=fps, seek_offset=seek_offset, progress_interval=progress)
            raw_field = detect_field_disparity_events(
                fd.get("intra", []), args.field_ratio, args.field_floor,
                args.field_min_frames, args.field_jump,
                args.field_baseline_win, args.field_return_frac,
                bands_even=fd.get("even"), bands_odd=fd.get("odd"),
                asym=args.field_asym) if fd else []
            whole_frame = [(e["start_frame"] - 1, e["end_frame"] + 1)
                           for e in (yavg_events + ydif_events)]
            for fe in raw_field:
                f0, f1 = fe["start_frame"], fe["end_frame"]
                if any(lo <= f0 <= hi or lo <= f1 <= hi for lo, hi in whole_frame):
                    continue
                band_events = [be for be in band_events
                               if be["end_frame"] < f0 - 1 or be["start_frame"] > f1 + 1]
                field_events.append(fe)

    # Optional per-line pass (separate decode; opt-in via --lines). A line
    # event coinciding with a field or band event is the same defect seen
    # finer, so it replaces them; one coinciding with a whole-frame event is
    # dropped.
    line_summary: list = []
    line_events = []
    if args.lines:
        width, height = probe_dimensions(args.input)
        pix = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                              "-show_entries", "stream=pix_fmt", "-of", "default=nw=1:nk=1",
                              args.input], capture_output=True, text=True).stdout.strip()
        use_chroma = pix.startswith(("yuv411", "yuv422", "yuv444", "yuvj422", "yuvj444"))
        print(f"Running line scan: {height - args.row_crop_bottom} lines per frame, "
              f"luma{' and chroma' if use_chroma else ' only (' + (pix or 'unknown') + ' chroma has no field resolution)'}...",
              file=sys.stderr)
        raw_lines = run_line_scan(args.input, args.start_time, scan_duration, fps, width, height,
                                  args.row_crop_bottom, args.line_jump, args.line_floor,
                                  args.line_chroma_jump, args.line_chroma_floor, args.line_asym,
                                  args.line_max_lines, use_chroma, persist=args.line_persist,
                                  whole_floor=args.line_whole_floor, tjump=args.line_tjump,
                                  twin=args.line_twin, motion=args.line_motion,
                                  relaxed_jump=args.line_relaxed_jump, relaxed_asym=args.line_relaxed_asym,
                                  isolation=args.line_isolation, torn_tiles=args.torn_tiles,
                                  seek_offset=seek_offset, progress_interval=progress,
                                  summary_out=line_summary if args.series else None,
                                  shift_bands=10 if args.series else 0)
        whole_frame = [(e["start_frame"] - 1, e["end_frame"] + 1)
                       for e in (yavg_events + ydif_events)]
        # Line events first, torn frames after: a torn frame a kept line
        # event covers is that damage already, described line by line.
        raw_lines.sort(key=lambda e: e.get("metric") == "TORN")
        work = list(raw_lines)
        while work:
            le = work.pop(0)
            f0, f1 = le["start_frame"], le["end_frame"]
            if le.get("metric") == "TORN":
                # Only the torn frames a kept line event does not cover go on:
                # a one-frame line in a five-frame torn run leaves four.
                pieces = torn_pieces(le, line_events)
                if pieces != [le]:
                    work[0:0] = pieces
                    continue
            touching = [we for we in yavg_events + ydif_events
                        if we["start_frame"] - 1 <= f1 and f0 <= we["end_frame"] + 1]
            if touching and le.get("metric") == "TORN":
                # Torn frames beside a whole-frame event are the same damage
                # running longer than the frame averages show: the event widens.
                we = touching[0]
                we["start_frame"], we["end_frame"] = min(we["start_frame"], f0), max(we["end_frame"], f1)
                we["frame_count"] = we["end_frame"] - we["start_frame"] + 1
                continue
            if any(lo <= f0 <= hi or lo <= f1 <= hi for lo, hi in whole_frame):
                continue
            band_events = [be for be in band_events
                           if be["end_frame"] < f0 - 1 or be["start_frame"] > f1 + 1]
            field_events = [fe for fe in field_events
                            if fe["end_frame"] < f0 - 1 or fe["start_frame"] > f1 + 1]
            line_events.append(le)

    events = yavg_events + ydif_events + band_events + field_events + line_events

    # Sort all events by start frame for unified output
    events.sort(key=lambda e: e["start_frame"])

    line_clusters = cluster_by_gap([e for e in events if e["type"] == "line"],
                                   max(1, round(args.cluster_window * fps)))
    cluster_of = {}
    line_only = [e for e in events if e["type"] == "line"]
    for ci, c in enumerate(line_clusters):
        for m in c["members"]:
            cluster_of[id(line_only[m])] = ci

    if args.events_json:
        record = {
            "input": os.path.abspath(args.input),
            "fps": fps,
            "seek_offset": seek_offset,
            # The bands a row-band event counts are laid out over the height
            # actually measured, so the rows one comes to cannot be worked
            # out from the picture height alone.
            "row_crop_bottom": args.row_crop_bottom,
            "cluster_window_secs": args.cluster_window,
            "clusters": [{
                "start_secs": seek_offset + c["start_frame"] / fps,
                "end_secs": seek_offset + (c["end_frame"] + 1) / fps,
                "count": len(c["members"]),
                "rows": list(c["rows"]) if c["rows"] else None,
            } for c in line_clusters],
            "events": [{
                "start_secs": seek_offset + ev["start_frame"] / fps,
                "end_secs": seek_offset + (ev["end_frame"] + 1) / fps,
                "start_frame": ev["start_frame"] + round(seek_offset * fps),
                "end_frame": ev["end_frame"] + round(seek_offset * fps),
                "frame_count": ev["frame_count"],
                "type": ev["type"],
                "metric": ev.get("metric"),
                "peak_value": ev["peak_value"],
                "min_value": ev["min_value"],
                "hot_band": ev.get("hot_band"),
                "n_bands": ev.get("n_bands"),
                "field": ev.get("field"),
                "rows": list(ev["rows"]) if ev.get("rows") else None,
                # Which plane's gate let a line event through, and the frame
                # medians it was measured against: the DVD side decodes grey,
                # so it cannot confirm a chroma-led event at all unless it
                # knows that is what it is looking at.
                "plane": ev.get("plane"),
                "frame_medians": ev.get("frame_medians"),
                "cluster": cluster_of.get(id(ev)),
            } for ev in events],
        }

    if args.series:
        # Everything the passes measured, not only the moments they objected
        # to. The passes above have already decoded the tape; the frame
        # metrics and the audio are the two that have not run yet, and both
        # are cheap beside what has.
        print(f"\nSeries -> {args.series}", file=sys.stderr)
        written = []
        print("  frame metrics (signalstats, idet, freezedetect, scdet, checksums)...",
              file=sys.stderr)
        metrics = run_frame_metrics(args.input, args.start_time, scan_duration, fps,
                                    progress_interval=progress)
        written.append(write_series(args.series, "frame_metrics", metrics))
        first_frame = round(seek_offset * fps)
        if line_summary:
            cols: dict[str, list] = {}
            for row in line_summary:
                for k, v in row.items():
                    if k == "band_shift":
                        for b, sh in enumerate(v):
                            cols.setdefault(f"shift_b{b:02d}", []).append(sh)
                    else:
                        cols.setdefault(k, []).append(v)
            # The line scan judges a frame between its neighbours, so its
            # rows are not every decoded frame and each carries which one it
            # was; that index is within the decode, and the file's own frame
            # is what the rest of the world counts in.
            within = [int(v) for v in cols.pop("frame", [])]
            cols = {"frame": [first_frame + i for i in within],
                    "secs": [round(seek_offset + i / fps, 6) for i in within], **cols}
            written.append(write_series(args.series, "line_summary", cols))
        if bands_ydif:
            written.append(write_series(args.series, "row_bands",
                                        addressed({f"ydif_b{b:02d}": v for b, v in enumerate(bands_ydif)},
                                                  first_frame, seek_offset, fps)))
        if bands_sp:
            written.append(write_series(args.series, "row_bands_sobel",
                                        addressed({f"sobel_b{b:02d}": v for b, v in enumerate(bands_sp)},
                                                  first_frame, seek_offset, fps)))
        if fd:
            cols = {}
            for kind, bands in fd.items():
                for b, v in enumerate(bands):
                    cols[f"{kind}_b{b:02d}"] = v
            written.append(write_series(args.series, "field_bands",
                                        addressed(cols, first_frame, seek_offset, fps)))
        written.append(write_series(args.series, "whole_frame",
                                    addressed({"yavg": yavg, "ydif": ydif},
                                              first_frame, seek_offset, fps)))
        if args.audio:
            print("  audio (level, dynamics, clipping, balance, spectral shape, mutes)...",
                  file=sys.stderr)
            audio = run_audio_series(args.input, args.start_time, scan_duration, ffmpeg=args.ffmpeg)
            silence = audio.pop("silence", [])
            written.append(write_series(args.series, "audio", audio))
            if silence:
                with open(os.path.join(args.series, "audio_silence.json"), "w", encoding="utf-8") as fh:
                    json.dump([{"start_secs": a, "end_secs": b} for a, b in silence], fh, indent=1)
                print(f"    {len(silence)} silence(s)", file=sys.stderr)
        print("  DV recording times...", file=sys.stderr)
        written.append(write_series(args.series, "dv_recording_time",
                                    dv_recording_times(args.input, seek_offset,
                                                       parse_seek_seconds(scan_duration)
                                                       if scan_duration else None,
                                                       fps)))
        for path in [w for w in written if w]:
            print(f"  {os.path.getsize(path) / 1048576:6.1f} MiB  {path}", file=sys.stderr)

    # The events are published last, once every pass has finished -- a pass
    # that fails raises PassFailed before this -- and whole: a reader never
    # finds a record that a failed run left behind or half wrote.
    if args.events_json:
        tmp = args.events_json + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(record, fh, indent=2)
            fh.write("\n")
        os.replace(tmp, args.events_json)

    if not events:
        print("No dropout events detected.")
        return 0

    print(f"Detected {len(events)} event(s):\n")
    print(f"{'#':>3}  {'Timestamp':>12}  {'Duration':>10}  {'Frames':>6}  "
          f"{'PeakY':>7}  {'MinY':>7}  {'Type'}")
    print("-" * 72)

    for i, ev in enumerate(events, 1):
        ts = abs_timestamp(seek_offset, ev["start_frame"], fps)
        duration_s = ev["frame_count"] / fps
        label = ev["type"]
        if label == "field":
            label += f" ({ev.get('field') or '?'} lines, band {ev['hot_band'] + 1}/{ev['n_bands']})"
        elif label == "line":
            lo, hi = ev["rows"]
            label += f" ({ev.get('field') or '?'} field, rows {lo}-{hi}, chroma {ev['min_value']:.0f})"
        print(f"{i:>3}  {ts:>12}  {duration_s:>9.3f}s  {ev['frame_count']:>6}  "
              f"{ev['peak_value']:>7.1f}  {ev['min_value']:>7.1f}  {label}")

        if args.verbose:
            for fi in range(ev["start_frame"], ev["end_frame"] + 1):
                frame_ts = abs_timestamp(seek_offset, fi, fps)
                print(f"       frame {fi:5d}  t={frame_ts}  "
                      f"YAVG={yavg[fi]:.3f}  YDIF={ydif[fi]:.3f}")

    # Line events are summarised by cluster: a dense stretch is a bad patch
    # of tape, one finding, while the isolated events are the ones to look
    # at individually.
    if line_clusters:
        dense = [c for c in line_clusters if len(c["members"]) >= 3]
        isolated = [c for c in line_clusters if len(c["members"]) == 1]
        print()
        print(f"Line events: {len(line_only)} in {len(line_clusters)} cluster(s) at a "
              f"{args.cluster_window:g} s gap: {len(isolated)} isolated, "
              f"{len(line_clusters) - len(dense) - len(isolated)} pairs, {len(dense)} dense stretches")
        if dense:
            print(f"{'stretch':>28}  {'events':>6}  {'rate':>6}  rows")
            for c in dense:
                t0 = seek_offset + c["start_frame"] / fps
                t1 = seek_offset + (c["end_frame"] + 1) / fps
                rows = f"{c['rows'][0]}-{c['rows'][1]}" if c["rows"] else "-"
                print(f"  {abs_timestamp(seek_offset, c['start_frame'], fps)}-"
                      f"{abs_timestamp(seek_offset, c['end_frame'] + 1, fps)}  "
                      f"{len(c['members']):>6}  {len(c['members']) / max(t1 - t0, 1e-6):>5.1f}/s  {rows}")

    # Generate view script alongside the input file unless suppressed.
    # Named <input_stem>_view_events.sh so it is unambiguous which tape
    # it belongs to when reviewing later.
    #
    # Events within --cluster-window seconds of each other are collapsed into
    # a single longer clip to avoid reviewing a dozen heavily overlapping
    # segments on sections of badly degraded tape.
    if not args.no_view_script:
        input_path = pathlib.Path(args.input).resolve()
        view_script_dir = pathlib.Path(args.view_script_dir or str(input_path.parent))
        script_path = view_script_dir / (input_path.stem + "_view_events.sh")
        if not view_script_dir.is_dir():
            parser.error(f"view script directory not found: {view_script_dir}")
        if script_path.exists() and not args.force_view_script:
            print(
                f"[ERROR] View script already exists: {script_path} "
                "(use --force-view-script to replace it)",
                file=sys.stderr,
            )
            return 1

        view_sh = pathlib.Path(args.view_dropout_script).resolve()

        # Group events into viewing clips
        clips = cluster_events_for_viewing(
            events,
            seek_offset=seek_offset,
            fps=fps,
            cluster_window=args.cluster_window,
            lead_in=args.view_lead_in,
            lead_out=args.view_lead_out,
        )

        with open(script_path, "w" if args.force_view_script else "x") as sf:
            sf.write("#!/usr/bin/env bash\n")
            sf.write(f"# View script for: {input_path.name}\n")
            sf.write("# Generated by detect_dropouts.py\n")
            sf.write(f"# {len(events)} event(s) in {len(clips)} viewing clip(s)\n")
            sf.write(f"# Cluster window: {args.cluster_window}s  "
                     f"Lead-in: {args.view_lead_in}s  "
                     f"Lead-out: {args.view_lead_out}s\n")
            sf.write("#\n")
            sf.write("# Clips are played sequentially -- quit each with q\n")
            sf.write("# to advance to the next.\n")
            sf.write("#\n")
            sf.write(f"INPUT={shlex.quote(str(input_path))}\n\n")

            for i, clip in enumerate(clips, 1):
                # Round clip duration up to the nearest second for the shell
                # call; view_dropout.sh takes an integer duration.
                clip_dur_int = max(1, int(clip["duration"]) + 1)

                sf.write(f"# Clip {i}/{len(clips)}"
                         f"  seek={clip['seek_ts']}"
                         f"  dur={clip['duration']:.1f}s"
                         f"  mid={clip['mid_ts']}"
                         f"  ({clip['event_count']} event(s))\n")
                sf.write(f"# Look for: {clip['summary']}\n")

                # List constituent events for reference
                for j, ev in enumerate(clip["events"], 1):
                    ev_ts = abs_timestamp(seek_offset, ev["start_frame"], fps)
                    ev_dur = ev["frame_count"] / fps
                    sf.write(f"#   event {j}: {ev_ts}  {ev_dur:.3f}s  {ev['type']}\n")

                # Build the events string for view_dropout.sh: each event
                # as "+Xs:type" offset from the clip start so the viewer
                # knows when and what to look for in the mpv title bar.
                clip_start_sec = (
                    int(clip["seek_ts"].split(":")[0]) * 3600
                    + int(clip["seek_ts"].split(":")[1]) * 60
                    + int(clip["seek_ts"].split(":")[2])
                )
                ev_tokens = []
                for ev in clip["events"]:
                    ev_start_sec = seek_offset + ev["start_frame"] / fps
                    offset = ev_start_sec - clip_start_sec
                    ev_tokens.append(f"+{offset:.1f}s:{ev['type']}")
                events_arg = ",".join(ev_tokens)

                sf.write(shlex.quote(str(view_sh))
                         + ' --seek "$INPUT" '
                         + clip["seek_ts"]
                         + f" {clip_dur_int}"
                         + f" {shlex.quote(events_arg)}\n\n")

        script_path.chmod(0o755)
        print(f"\nView script: {script_path}  "
              f"({len(clips)} clip(s) for {len(events)} event(s))",
              file=sys.stderr)

    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except PassFailed as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
