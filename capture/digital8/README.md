# Sony Digital8 Capture

These tools capture native Digital8 recordings, digitize analog Video8/Hi8
tapes through compatible Sony Digital8 camcorders, and capture an external
analog source through DV passthrough.

## Camcorder compatibility

Digital8 recordings use the DV bitstream, so a Digital8 camcorder connected by
i.LINK/IEEE 1394/FireWire behaves like a DV device. Analog playback and DV
passthrough are separate, model-dependent capabilities:

- **Analog playback** is required to play Video8 or Hi8 tapes in the camcorder.
- **Passthrough** is required to accept a live composite or S-Video input,
  convert it to DV, and send it to the computer over FireWire without first
  recording it to tape.

Consult the **Camera model variations** and **Analog recordings** model table
on the [Digital8 Wikipedia page](https://en.wikipedia.org/wiki/Digital8) and
check both the `Analog playback` and `Passthrough` columns for the exact model
and regional suffix. The table reports that 2000-and-newer models with analog
playback generally support DV passthrough, but capability varies and entries
marked `N/A` should be confirmed in the camcorder's Sony manual. Wikipedia is
a convenient model index, not a substitute for the manufacturer's manual.

## Preparing a tape after extended storage

Video8, Hi8, and Digital8 are magnetic video-cassette formats. The handling
precautions below are supported by general magnetic-cassette preservation
guidance. The commonly recommended fast-forward/rewind conditioning sequence,
however, comes from guidance written specifically for VHS. No authoritative
source was found that validates that sequence specifically for 8 mm cassettes.

1. Let a tape moved from cool or cold storage acclimate to the playback room
   before loading it. Keep it sealed while warming so condensation cannot form.
   Depending on the temperature difference, acclimation may take a couple of
   days.
2. Inspect the cassette, labels, windows, and visible tape-pack edges. Do not
   load a cassette with mould, moisture or liquid damage, debris, a damaged
   shell, shedding tape, or an obviously irregular or loose pack. Mouldy media
   can contaminate the camcorder and other tapes; isolate it and consult a
   media-conservation specialist.
3. Use a clean, well-maintained, known-good camcorder. Engage the cassette
   fully. Avoid prolonged pause/still mode and unnecessary shuttle cycles.
   Always press **Stop** before changing between fast-forward and rewind.
4. If a healthy tape has an uneven pack after extended storage, a cautious
   optional conditioning cycle is to fast-forward once to the end, press
   **Stop**, wait a few seconds, rewind once to the beginning, and press
   **Stop** again. This sequence is documented for VHS; applying it to Video8,
   Hi8, or Digital8 is a conservative extrapolation, not format-specific
   archival guidance. Follow the camcorder manual or a media specialist's
   advice for valuable or questionable tapes.
5. Watch and listen throughout any wind. It should remain smooth. Stop
   immediately if the tape binds, squeals, sheds material, slows erratically,
   or the camcorder reports a transport error. Do not retry repeatedly; seek
   professional inspection.

Source scope matters:

- The Library of Congress's
  [care guidance](https://www.loc.gov/preservation/care/record.html) covers
  magnetic audio and video cassettes generally. It recommends acclimation,
  clean and maintained equipment, minimal handling, storing a played cassette
  without rewinding, and rewinding immediately before its next playback. That
  storage-position advice is general rather than Hi8-specific.
- The Canadian Conservation Institute's
  [videotape digitization bulletin](https://www.canada.ca/en/conservation-institute/services/conservation-preservation-publications/technical-bulletins/digitization-vhs-video-tapes.html)
  provides the one-cycle fast-forward/stop/rewind procedure and explicitly says
  not to use it on fragile or suspect media, but the bulletin is about VHS.
- The University of Illinois
  [videotape format guide](https://psap.library.illinois.edu/collection-id-guide/videotape.html)
  identifies Video8 and Hi8 as magnetic tape-based video-cassette formats, but
  does not prescribe a format-specific retensioning or storage position.

## Tools

- `capture_tape.sh` captures native Digital8 or analog Video8/Hi8 tapes played
  inside a compatible camcorder.
- `capture_passthrough.sh` captures a VCR or other live analog source connected
  to a passthrough-capable camcorder. It disables AV/C transport commands
  because there is no camcorder tape to control.

The capture scripts currently use NTSC 30000/1001 timing for their progress
calculations. PAL users should not rely on the displayed time estimates until
PAL timing is implemented.

## Capture usage

Before recording, confirm the capabilities above and configure the camcorder.
The [Sony DCR-TRV330 settings guide](../docs/Sony_DCR-TRV330_Settings.md)
covers the tested model; check the manufacturer's manual for other models.
For external VHS passthrough, also follow the [VCR settings](../docs/vhs_to_dv/).
Make a short test recording and check its picture, sound and capture log
before recording a whole tape.

Follow the [installation steps](../../README.md#getting-started), including
`dvgrab`, then run the examples from the repository root. The commands below
write raw `.dv` files; AVI conversion is only for older AVI captures.

Both scripts create a timestamped session directory below the capture root.
The default root is
`$VIDEO_PRESERVATION_ROOT/captures`, or
`~/VideoPreservation/captures` when that environment variable is
unset. Use `-o` with an absolute path to override it. Spaces in identifiers and
descriptions become underscores, and unsafe filename characters are removed.

Run either script with `--help` for a command summary. Invoking one without
arguments also shows its help.

### Tape capture

Use `capture_tape.sh` with `-t hi8` (the default) for analog Video8 or Hi8
playback, or `-t dv` for a native Digital8 recording:

```console
capture/digital8/capture_tape.sh -t hi8 hi8-1998-2000 "Family tape"
capture/digital8/capture_tape.sh -t dv tape-07
```

The session directory is named
`TAPE_ID[_DESCRIPTION]_YYYYMMDD_HHMM`. In `hi8` mode, the capture produces one
session-named raw DV file; a signal interruption causing `dvgrab` to autosplit
it is a fault, reported as described under
[What an autosplit means](#what-an-autosplit-means). Analog Video8/Hi8 recordings have no trustworthy embedded
recording date, so the session name uses the capture date. Including a known
date range in `TAPE_ID` makes the files easier to identify later.

In `dv` mode, `dvgrab` creates one raw DV file per recording segment and uses
the embedded recording date in names such as
`tape-07_2004.01.07_14-23-11.dv`. A numeric suffix distinguishes segments with
the same timestamp. After capture, the script reports the distinct recording
dates it found.

### Analog passthrough capture

Connect the external player's composite or S-Video output to the camcorder,
enable the camcorder's DV passthrough mode, and cue the source. Start playback
on the external player before running the script:

```console
capture/digital8/capture_passthrough.sh vhs-001
capture/digital8/capture_passthrough.sh -d 37:00 vhs-001 "Family tape"
```

Use `-d` to stop after a known duration; it accepts `HH:MM:SS`, `MM:SS`, or a
number of seconds. Otherwise, press Ctrl+C to end capture, then stop the source
player. The script disables AV/C transport control because the external player
cannot be controlled over FireWire.

Passthrough progress is elapsed capture time, not source-tape position. Any DV
timecodes are generated during conversion and do not represent the source
recording date. Output uses the same timestamped session naming as analog tape
capture.

## What an autosplit means

Both scripts pass `--autosplit` to `dvgrab` deliberately. Do not remove it. It
does not mean the same thing in each mode.

**Digital8 tape — `capture_tape.sh -t dv`.** A split is an ordinary boundary
between recordings on the tape: `--autosplit` follows the timecode
discontinuity where one recording session ends and the next begins. Several
files are the expected result, and each is announced neutrally as `>>> NEW
SEGMENT` / `>>> SEGMENT DONE`.

**Analog Hi8 or Video8 — `capture_tape.sh -t hi8`, the default.** An analog
tape has no valid embedded timecode, so there is no discontinuity for
`--autosplit` to follow and it can only fire on signal loss.

**Analog passthrough — `capture_passthrough.sh`,** from a VHS deck or any other
external source, which likewise plays straight through.

For both analog paths the rule is the same: playback runs continuously and
should never be paused deliberately during a capture, so **one clean pass
produces exactly one file**. A second file means the DV signal stopped, and the
likely causes are all faults:

- the source player paused, stopped, or reached the end of the recording;
- signal or tracking loss, worn tape or dirty heads, or a dropout long enough
  to break the signal;
- a transport problem in the source deck;
- a FireWire or A/V cable interruption;
- (passthrough) the camcorder dropping out of passthrough mode.

Both tools raise this twice: a `SIGNAL INTERRUPTED` banner at the moment the
new file opens, naming both files so the gap can be found, and a `CAPTURE
INTERRUPTED` banner in the post-capture audit summary. Neither summary reports
a split analog capture as an unqualified success. The neutral `NEW SEGMENT`
wording is reserved for `-t dv`, so the banner keeps its meaning.

Every file that was written is audited and published — nothing is discarded.
Each file can be individually intact while the capture as a whole is
incomplete, because **the missing content is between the files, not inside
them**. Review the boundary and re-capture the affected span.

## Dependencies

Both scripts require `dvgrab`, `ffprobe`, `bc`, and GNU `awk`. Tape capture also
requires `stdbuf` from GNU coreutils. Passthrough capture can operate without
`stdbuf`, but its progress lines may be delayed until buffered output is
flushed.
