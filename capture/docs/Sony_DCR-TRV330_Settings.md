# Sony DCR-TRV330 Capture Settings

These are the normal settings for transferring Digital8, playing Hi8/Video8
tapes internally, or using the camcorder as an analog-to-DV bridge for an
external VCR.

## Normal capture configuration

- Set the power switch to `VCR`.
- Set `A/V -> DV OUT` to `ON` so the converted signal is available through
  i.LINK/FireWire.
- Set `DISPLAY` to `LCD` so status information remains on the camcorder display
  rather than being included in an analog output.
- Leave `PB MODE` on `AUTO` unless the camcorder has difficulty identifying a
  particular tape.
- Use `HiFi SOUND: STEREO` for analog 8 mm recordings unless troubleshooting a
  tape with a damaged or unsuitable audio track.
- Leave `TBC` and `DNR` enabled as the normal configuration.

Connect i.LINK/DV OUT to the capture computer through FireWire. For an external
analog source, use S-Video when both devices support it and connect the red and
white analog audio leads separately.

## Hi8 and Video8 tapes played internally

When the camcorder plays an analog tape in its own transport, its TBC and DNR
can process the signal before DV encoding:

- TBC normally improves timing stability and should remain enabled.
- DNR normally reduces analog noise and should remain enabled.

Only disable one of them when investigating a problem on a specific tape. For
example, compare a motion-heavy passage with DNR on and off if it appears to
produce trails or afterimages. Such exceptions should be recorded with the
capture rather than adopted as the default for all tapes.

Capture the resulting DV stream with
[`digital8/capture_tape.sh`](../digital8/capture_tape.sh).

## Digital8 tapes played internally

Digital8 recordings already contain DV data. Transfer them through FireWire
without re-encoding. TBC and DNR apply to analog 8 mm playback and should not
meaningfully alter a Digital8 transfer, so the normal configuration can be
left in place.

Some Digital8 recordings use 32 kHz audio represented as two DV audio streams.
Confirm the audio layout after capture, especially before passing the file to a
tool that expects one 48 kHz stream.

## External analog passthrough

For a VHS or other external analog source:

1. Remove any tape from the camcorder.
2. Connect the source's analog output to the camcorder input.
3. Set the camcorder to `VCR` with `A/V -> DV OUT` enabled.
4. Capture the converted DV stream with
   [`digital8/capture_passthrough.sh`](../digital8/capture_passthrough.sh).

The camcorder's TBC and DNR process analog tapes played by its own transport;
they do not stabilize or denoise the external passthrough input. Leave the
settings enabled so the camcorder remains in its normal configuration, but do
not rely on them to correct an unstable VCR signal. Signal correction, when
needed, must occur in the external playback chain before the camcorder.

The external VCR settings are documented separately under [`vhs_to_dv/`](vhs_to_dv/).

## Capture verification

After every transfer:

- Check the capture log for dropped frames or I/O errors.
- Confirm codec, dimensions, field order, frame rate, audio stream count, and
  sample rate.
- Preserve the untouched DV capture and its log.
- Record any tape-specific departure from the normal TBC/DNR settings.
