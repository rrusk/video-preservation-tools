"""av_sync_check.py: an encode's audio against its picture -- where the
programme audio starts, whether the container discards the encoder delay, and
where the audio ends against the source's -- each to one output picture.
Small files made with ffmpeg; no media or archive access."""
import importlib.util
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'lib/av_sync_check.py'
spec = importlib.util.spec_from_file_location('av_sync_check', TOOL)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

PICTURE = 1001 / 30000          # one picture at 29.97 fps
BLOCK = 1024 / 48000            # one AAC block at 48 kHz


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *map(str, args)], check=True)


@pytest.fixture(scope="module")
def media(tmp_path_factory):
    """A 2 s source -- a picture and a PCM tone that start together -- and an
    MP4 encoded from it as the encoders here write one."""
    if not shutil.which("ffmpeg") or not shutil.which("ffprobe"):
        pytest.skip("ffmpeg and ffprobe make the files")
    d = tmp_path_factory.mktemp("av_sync")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=160x120:rate=30000/1001:duration=2",
           "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=2",
           "-map", "0:v", "-map", "1:a", "-c:v", "ffv1", "-c:a", "pcm_s16le", d / "source.mkv")
    ffmpeg("-i", d / "source.mkv", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", d / "good.mp4")
    return d


def encode(media, name, audio_filter):
    out = media / name
    ffmpeg("-i", media / "source.mkv", "-c:v", "libx264", "-preset", "ultrafast",
           "-af", audio_filter, "-c:a", "aac", out)
    return out


def verdict(media, output, audio="encoded", source="source.mkv"):
    return m.check(str(output), str(media / source), 0.0, audio)


def test_an_aligned_encode_passes_every_check(media):
    passed, errors = verdict(media, media / "good.mp4")
    assert not errors
    assert [line.split(":")[0] for line in passed] == ["A/V origin", "A/V delay", "A/V duration"]
    assert "audio starts at 0.000000s, with the picture at 0.000000s; limit 33.4 ms = 1 picture" in passed[0]
    assert "1024 leading samples discarded: the AAC encoder's delay" in passed[1]


# The end may be early by one picture and late by one picture plus the AAC
# block the encoder pads its last one to. 40 ms early passed the packet-based
# rule this replaced (two AAC packets + 10 ms = 52.7 ms either way).
@pytest.mark.parametrize("name, audio_filter, ok", [
    ("early_20.mp4", "atrim=end=1.980", True),
    ("early_40.mp4", "atrim=end=1.960", False),
    ("late_50.mp4", "apad=pad_dur=0.050", True),
    ("late_60.mp4", "apad=pad_dur=0.060", False),
])
def test_the_end_keeps_to_one_picture_and_late_one_codec_block(media, name, audio_filter, ok):
    passed, errors = verdict(media, encode(media, name, audio_filter))
    assert (not errors) == ok, errors
    if not ok:
        assert errors[0].startswith("[ERROR] A/V duration verification failed: audio ends at ")
        assert f"limit {PICTURE * 1000:.1f} ms early, {(PICTURE + BLOCK) * 1000:.1f} ms late" in errors[0]


# A track counts samples, but the end it presents is placed by a container time
# in whole milliseconds: FFmpeg's MP4 edit list, in its movie time scale, and
# Matroska's timestamps. So the end is held to one picture plus that millisecond,
# and no further. On real tape the audio sits exactly one picture from its end,
# where this rounding alone would decide the result.
@pytest.mark.parametrize("past_the_picture_ms, ok", [(0.683, True), (0.999, True), (1.010, False), (1.500, False)])
def test_the_end_allows_the_millisecond_a_container_places_it_to(media, monkeypatch, past_the_picture_ms, ok):
    real = m.packet_span

    def moved_end(path, stream, *args, **kwargs):
        span = real(path, stream, *args, **kwargs)
        if span and path.endswith("good.mp4") and stream.startswith("a"):
            return span[0], 2.0 - PICTURE - past_the_picture_ms / 1000
        return span

    monkeypatch.setattr(m, "packet_span", moved_end)
    passed, errors = verdict(media, media / "good.mp4")
    assert not errors if ok else any("A/V duration verification failed" in e for e in errors)
    shown = passed[-1] if ok else errors[-1]
    assert "limit 33.4 ms early" in shown and "+ 1.0 ms of container time rounding" in shown


# A preview clip cuts each stream at its own packet boundary and has a fixed
# allowance for it, so the container's millisecond is not added on top: half a
# millisecond past that allowance fails, on either side.
@pytest.mark.parametrize("end_moved_ms, ok", [(-149.9, True), (-150.5, False), (149.9, True), (150.5, False)])
def test_a_preview_clip_gets_no_container_allowance_on_top_of_its_own(media, monkeypatch, end_moved_ms, ok):
    real = m.packet_span
    picture_end = []

    def moved_end(path, stream, *args, **kwargs):
        span = real(path, stream, *args, **kwargs)
        if stream.startswith("v"):
            picture_end.append(span[1])
        elif path.endswith("good.mp4"):
            return span[0], picture_end[0] + end_moved_ms / 1000
        return span

    monkeypatch.setattr(m, "packet_span", moved_end)
    _, errors = m.check(str(media / "good.mp4"), str(media / "source.mkv"), 0.0, "encoded", clip=True)
    assert not errors if ok else any("A/V duration verification failed" in e for e in errors)


def test_a_lost_encoder_delay_fails_though_it_is_less_than_a_picture(media):
    # Audio taken through Matroska as ffmpeg 4.4 writes it and muxed back with
    # the picture: the start-up block plays as sound, 21.3 ms late -- inside
    # one picture at 29.97 fps, so only the delay check sees it.
    ffmpeg("-i", media / "good.mp4", "-map", "0:a", "-c", "copy", media / "audio.mka")
    ffmpeg("-i", media / "good.mp4", "-i", media / "audio.mka", "-map", "0:v", "-map", "1:a", "-c", "copy",
           media / "lost_delay.mp4")
    passed, errors = verdict(media, media / "lost_delay.mp4")
    assert any(p.startswith("A/V origin:    verified (audio starts at 0.021333s, 21.3 ms after") for p in passed)
    assert errors == ["[ERROR] A/V delay verification failed: the container discards 0 leading samples, and the "
                      "audio carries 1024 (the AAC encoder's delay), so a player sounds 21.3 ms of the encoder's "
                      "start-up block that is not programme audio; the programme sound starts 21.3 ms after the "
                      "picture."]


def test_a_picture_moved_with_the_undiscarded_delay_passes(media):
    # ffmpeg's Matroska remux keeps the block and starts the picture that much
    # later: the programme sound still starts with the picture.
    ffmpeg("-i", media / "good.mp4", "-map", "0", "-c", "copy", media / "remux.mkv")
    passed, errors = verdict(media, media / "remux.mkv")
    assert not errors
    assert "none of the 1024 delay samples discarded, and the picture starts 21.0 ms after the audio" in passed[1]


def test_audio_placed_later_than_one_picture_fails_its_origin(media):
    ffmpeg("-i", media / "good.mp4", "-itsoffset", "0.040", "-i", media / "good.mp4",
           "-map", "0:v", "-map", "1:a", "-c", "copy", media / "late_start.mp4")
    passed, errors = verdict(media, media / "late_start.mp4")
    assert any(e.startswith("[ERROR] A/V origin verification failed: audio starts at 0.0") and
               "limit 33.4 ms = 1 picture at 29.970 fps." in e for e in errors), errors


def test_the_limit_is_one_picture_of_the_output(media):
    # At 59.94 fps a picture is 16.7 ms, and the same lost delay fails the
    # origin too.
    ffmpeg("-i", media / "source.mkv", "-vf", "fps=60000/1001", "-c:v", "libx264", "-preset", "ultrafast",
           "-c:a", "aac", media / "field_rate.mp4")
    ffmpeg("-i", media / "field_rate.mp4", "-map", "0:a", "-c", "copy", media / "field_rate.mka")
    ffmpeg("-i", media / "field_rate.mp4", "-i", media / "field_rate.mka", "-map", "0:v", "-map", "1:a",
           "-c", "copy", media / "field_rate_lost.mp4")
    assert verdict(media, media / "field_rate.mp4")[1] == []
    passed, errors = verdict(media, media / "field_rate_lost.mp4")
    assert "[ERROR] A/V origin verification failed: audio starts at 0.021333s, 21.3 ms after the picture at " \
           "0.000000s; limit 16.7 ms = 1 picture at 59.940 fps." in errors


def test_copied_pcm_carries_no_delay_and_no_codec_block(media):
    ffmpeg("-i", media / "source.mkv", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "copy",
           media / "pcm.mkv")
    passed, errors = verdict(media, media / "pcm.mkv", audio="copied")
    assert not errors
    assert "no leading samples discarded, as in the copied source" in passed[1]
    assert passed[2].endswith(f"limit {PICTURE * 1000:.1f} ms early, {PICTURE * 1000:.1f} ms late "
                              f"= 1 picture at 29.970 fps, each + 1.0 ms of container time rounding)")


def test_a_source_s_end_is_where_its_sound_stops_not_its_padded_last_frame(media):
    # Opus codes 20 ms frames and marks the padding of its last one for the
    # decoder to discard: 912 samples (19 ms) here. Counted as sound, the
    # source's end would sit 19 ms past where it stops, and an AAC encode of
    # it, cut at the first picture as the encoders cut it, would read as
    # ending more than one 59.94 fps picture early.
    if "libopus" not in subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True,
                                       text=True).stdout:
        pytest.skip("ffmpeg has no Opus encoder")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=160x120:rate=60000/1001:duration=2",
           "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=1.9945",
           "-map", "0:v", "-map", "1:a", "-c:v", "ffv1", "-c:a", "libopus", media / "opus.mkv")
    probe = lambda *a: subprocess.run(["ffprobe", "-v", "error", *a, str(media / "opus.mkv")],
                                      capture_output=True, text=True, check=True).stdout
    assert "discard_padding=912" in probe("-select_streams", "a:0", "-show_entries",
                                          "packet=pts:packet_side_data_list", "-of", "compact=p=0")
    origin = float(probe("-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time",
                         "-read_intervals", "%+#1", "-of", "default=nw=1:nk=1").split()[0])
    start = float(probe("-show_entries", "format=start_time", "-of", "csv=p=0"))
    ffmpeg("-i", media / "opus.mkv", "-vf", "setpts=PTS-STARTPTS", "-c:v", "libx264", "-preset", "ultrafast",
           "-af", f"atrim=start={origin - start:.6f},asetpts=PTS-STARTPTS", "-c:a", "aac", media / "from_opus.mp4")
    passed, errors = m.check(str(media / "from_opus.mp4"), str(media / "opus.mkv"), origin, "encoded")
    assert not errors
    assert "source audio end 1.995000s" in passed[2]          # 2.014 s of frames, less 19 ms of padding


def test_an_encoder_whose_delay_is_not_known_is_not_passed(media):
    ffmpeg("-i", media / "source.mkv", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "ac3",
           media / "ac3.mp4")
    passed, errors = verdict(media, media / "ac3.mp4")
    assert not any(p.startswith(("A/V origin", "A/V delay")) for p in passed)
    assert "[ERROR] A/V origin verification failed: the encoder delay of ac3 is not known" in errors[0]


def test_a_preview_clip_is_held_to_its_own_picture_end(media):
    ffmpeg("-t", "1", "-i", media / "source.mkv", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
           media / "clip.mp4")
    passed, errors = m.check(str(media / "clip.mp4"), str(media / "source.mkv"), 0.0, "encoded", clip=True)
    assert not errors
    assert "= output video end (preview clip" in passed[2]


def test_an_unreadable_output_is_a_failure(media, tmp_path):
    junk = tmp_path / "junk.mp4"
    junk.write_bytes(b"not a video")
    r = subprocess.run([sys.executable, str(TOOL), "--video-origin", "0", "--audio", "encoded",
                        str(junk), str(media / "source.mkv")], capture_output=True, text=True)
    assert r.returncode == 1 and "could not be read" in r.stderr


@pytest.mark.parametrize("argv, message", [
    (["--audio", "encoded", "a", "b"], "--video-origin and --audio are required"),
    (["--video-origin", "nan", "--audio", "encoded", "a", "b"], "--video-origin is not a number of seconds"),
    (["--video-origin", "0", "--audio", "both", "a", "b"], "--audio is encoded or copied"),
    (["--video-origin", "0", "--audio", "encoded", "a"], "expected OUTPUT and SOURCE"),
    (["--frobnicate"], "unknown option: --frobnicate"),
])
def test_usage_errors(argv, message):
    r = subprocess.run([sys.executable, str(TOOL), *argv], capture_output=True, text=True)
    assert r.returncode == 2 and message in r.stderr and "Try 'av_sync_check.py --help'" in r.stderr
