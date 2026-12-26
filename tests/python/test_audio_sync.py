"""Native timestamp recovery, sample-ordinal priming checks, and weak matches."""
import json
from fractions import Fraction
from pathlib import Path
import subprocess
import struct
import sys

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "lib"))
from audio_sync import Window, correlate, decode_window, measure, run, decode_pictures, picture_match
from mp4_timing import read_timing, edit_offset, expanded_table


def ffmpeg(*args):
    run(["ffmpeg", "-nostdin", "-v", "error", *map(str, args)])


@pytest.fixture(scope="module")
def media(tmp_path_factory):
    d = tmp_path_factory.mktemp("sync & 音")
    source = d / "-source & 音.wav"
    good, adts, late, gaps = [d/name for name in ("good.mp4", "raw.aac", "late.m4a", "gaps.m4a")]
    ffmpeg("-f", "lavfi", "-i", "anoisesrc=r=48000:d=12:a=0.2:c=pink:s=123", "-ac", "2", source)
    ffmpeg("-f", "lavfi", "-i", "nullsrc=s=64x48:r=60000/1001:d=12,"
           "geq=lum='16+mod(X*13+Y*29+N*31,220)':cb=128:cr=128", "-i", source,
           "-c:v", "libx264", "-preset", "fast", "-bf", "2", "-c:a", "aac", "-b:a", "192k", good)
    ffmpeg("-i", good, "-map", "0:a:0", "-c", "copy", "-f", "adts", adts)
    ffmpeg("-itsoffset", "0.033", "-i", adts, "-c", "copy", late)
    ffmpeg("-i", source, "-af", r"asetpts=PTS+0.006/TB*gte(T\,4)",
           "-c:a", "aac", "-b:a", "192k", gaps)
    return source, good, late, gaps


def test_reject_silence_and_repeated_tone():
    assert not correlate(np.zeros(10000), np.zeros(10000), 1000)["conclusive"]
    t = np.arange(48000)/48000
    tone = np.sin(2*np.pi*1000*t)
    assert not correlate(tone, np.roll(tone, 1024), 2000)["conclusive"]


def test_known_lag_and_competing_match():
    x = np.random.default_rng(7).normal(0, .1, 20000)
    y = np.r_[np.zeros(1024), x[:-1024]]
    r = correlate(x, y, 2000)
    assert r["conclusive"] and r["lag_samples"] == 1024


def test_each_frame_places_its_own_samples():
    w = Window(np.ones(12), [1., 1.1, 1.3], [4, 4, 4], 100)
    assert w.times([0, 5, 10]) == pytest.approx([1., 1.11, 1.32])
    assert w.index_at(1.11) == 5
    with pytest.raises(ValueError, match="outside"):
        w.index_at(1.2)


def test_mp4_tables_equal_demuxer_including_edits_and_b_frames(media):
    for path in media[1:]:
        tracks = read_timing(path)
        for track in tracks:
            selector = "a:0" if track["type"] == "audio" else "v:0"
            result = json.loads(run(["ffprobe", "-v", "error", "-select_streams", selector,
                                     "-show_packets", "-show_entries", "packet=pts_time",
                                     "-of", "json", str(path)]).stdout)
            expected = [float(p["pts_time"]) for p in result["packets"]]
            assert track["pts"] == pytest.approx(expected, abs=0.00000051)


def test_seeked_samples_separate_priming_from_positive_start(media):
    source, good, late, _ = media
    original = decode_window(source, 2, 4)
    a, b = decode_window(good, 2, 4), decode_window(late, 2, 4)
    good_match, late_match = measure(original, a, 2, 4, .1), measure(original, b, 2, 4, .1)
    assert good_match["conclusive"] and late_match["conclusive"]
    assert good_match["placement_samples_median"] == pytest.approx(0, abs=1)
    assert late_match["placement_samples_median"] == pytest.approx(1024+1584, abs=1)
    assert (late_match["copy_sample_number_at_source_anchor"]
            - good_match["copy_sample_number_at_source_anchor"]) == 1024
    # Independently establish the control's sample-zero alignment with PCM.
    head = decode_window(source, 0, 4)
    for path, expected in ((good, 0), (late, 1024)):
        copy = decode_window(path, 0, 4)
        result = correlate(head.audio[:4*48000], copy.audio[:4*48000], 5000)
        assert result["conclusive"] and result["lag_samples"] == expected


def test_native_timestamps_survive_ffmpeg_audio_clock_smoothing(media):
    window = decode_window(media[3], 2, 6)
    gaps = np.diff(window.pts)-window.counts[:-1]/48000
    assert gaps.max() >= .0059


def test_cli_collision_and_seek_interface(media, tmp_path):
    tool = ROOT/"dv/measure_av_sync.py"
    source, good, late, _ = media
    out = tmp_path/"report.json"
    result = subprocess.run([sys.executable, str(tool), "--start", "00:02", "--duration", "4",
                             "--search-seconds", ".1", "--sample-count-control", str(good),
                             "--output", str(out), str(source), str(late)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    report = json.loads(out.read_text())
    assert report["priming_verdict"] == "1024-sample delay"
    old = out.read_bytes()
    again = subprocess.run([sys.executable, str(tool), "--output", str(out), str(source), str(good)],
                            capture_output=True, text=True)
    assert again.returncode == 2 and out.read_bytes() == old
    for args, status in ((["--help"], 0), (["--version"], 0), (["--unknown"], 2), ([], 2)):
        assert subprocess.run([sys.executable, str(tool), *args], capture_output=True).returncode == status


# The copy starts 33 ms after the control. Measured from their own first
# timestamps, the two would be read at source samples 1584 apart.
def test_sample_count_comparison_at_the_programme_start_uses_one_source_sample(media, tmp_path):
    source, good, late, _ = media
    out = tmp_path/"start.json"
    result = subprocess.run([sys.executable, str(ROOT/"dv/measure_av_sync.py"), "--duration", "4",
                             "--search-seconds", ".1", "--sample-count-control", str(good),
                             "--output", str(out), str(source), str(late)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    report = json.loads(out.read_text())
    window = report["windows"][0]
    assert window["effective_start_seconds"] == window["control"]["effective_start_seconds"] == pytest.approx(.033)
    assert window["source_anchor_local_sample"] == window["control"]["source_anchor_local_sample"]
    assert window["ordered_difference_vs_control_samples"] == 1024
    assert report["priming_verdict"] == "1024-sample delay"


def test_picture_match_detects_a_shift_and_rejects_still_shots(media, tmp_path):
    good = media[1]
    shifted = tmp_path/"shifted.mp4"
    ffmpeg("-copyts", "-itsoffset", "0.033366667", "-i", good, "-map", "0", "-c", "copy", shifted)
    source = decode_pictures(good, 2, 3)
    same = picture_match(source, decode_pictures(good, 2, 3))
    late = picture_match(source, decode_pictures(shifted, 2, 3))
    assert same["conclusive"] and same["shift_seconds_median"] == 0
    # FFmpeg rounds this positive empty edit to the 1 kHz movie timescale.
    assert late["conclusive"] and late["shift_seconds_median"] == pytest.approx(.033, abs=1e-8)
    still = (np.arange(30)/30, np.tile(np.ones(100)/10, (30, 1)))
    assert not picture_match(still, still)["conclusive"]


def test_picture_cli_uses_decoded_scan_type(media, tmp_path):
    tool = ROOT/"dv/measure_av_sync.py"
    output = tmp_path/"picture.json"
    result = subprocess.run([sys.executable, str(tool), "--picture", "--duration", "4",
                             "--picture-duration", "3", "--start", "2", "--search-seconds", ".1",
                             "--output", str(output), str(media[1]), str(media[1])],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    report = json.loads(output.read_text())
    assert report["picture_content_verified"]
    assert report["windows"][0]["added_av_error_ms"] == pytest.approx(0)


def test_mpeg_ps_decoder_preroll_without_packet_positions(media, tmp_path):
    ps = tmp_path/"dvd.mpg"
    ffmpeg("-i", media[1], "-r", "30000/1001", "-c:v", "mpeg2video", "-c:a", "ac3",
           "-b:a", "192k", "-f", "mpeg", ps)
    source, candidate = decode_window(media[0], 2, 4), decode_window(ps, 2, 4)
    result = measure(source, candidate, 2, 4, 1.)
    assert result["conclusive"]
    assert .45 < result["placement_samples_median"]/48000 < .6


def test_matroska_frames_take_the_stream_times_not_the_decoder_clock(media, tmp_path):
    # Matroska times audio in whole milliseconds, while ffmpeg's decoded
    # frames count samples: a 4096-sample PCM frame is 85.333 ms, so the two
    # differ by up to half a millisecond, and the join must still find every
    # frame.
    mkv = tmp_path/"pcm.mkv"
    ffmpeg("-i", media[0], "-c:a", "pcm_s16le", mkv)
    window = decode_window(mkv, 2, 4)
    ms = window.pts*1000
    assert len(window.pts) > 100 and set(window.counts[:-1]) == {4096}
    assert np.abs(ms - np.round(ms)).max() < 1e-6
    assert set(np.round(np.diff(ms)).astype(int)) == {85, 86}


@pytest.mark.parametrize("kind", ["wav", "wav44100", "dv", "mp4", "mkv", "mpg"])
def test_a_seeked_window_joins_the_same_frames_as_one_decoded_from_the_start(media, tmp_path, kind):
    # From 2 s the window decodes from the start of the file. From 10 s ffmpeg
    # seeks to a picture or packet near 5 s, so its decoder clock starts
    # there; every frame it decodes must still join to the stream frame at the
    # same time, and its sound sit at the same times. In the WAV the seek lands
    # on 5 s itself, part-way into a packet of the reading from the start, so
    # the two read the PCM in differently placed packets. In the MPG the seek
    # lands inside a group of AC3 frames sharing one timestamp. AC3's decoder
    # dithers with a generator that runs from the first frame it decodes, so
    # there the samples differ slightly; their times must not.
    if kind == "wav":
        path = media[0]
    elif kind == "wav44100":
        path = tmp_path/"44100.wav"
        ffmpeg("-i", media[0], "-ar", "44100", path)
    elif kind == "dv":
        path = tmp_path/"tape.dv"
        # The DV muxer refuses a frame its audio does not fill: 350 frames
        # (11.7 s) with the audio padded beyond them.
        ffmpeg("-i", media[1], "-af", "apad=whole_dur=13", "-frames:v", "350", "-target", "ntsc-dv", path)
    elif kind == "mp4":
        path = media[1]
    elif kind == "mkv":
        path = tmp_path/"pcm.mkv"
        ffmpeg("-i", media[0], "-c:a", "pcm_s16le", path)
    else:
        path = tmp_path/"dvd.mpg"
        ffmpeg("-i", media[1], "-r", "30000/1001", "-c:v", "mpeg2video", "-c:a", "ac3",
               "-b:a", "192k", "-f", "mpeg", path)
    whole, seeked = decode_window(path, 2, 4), decode_window(path, 10, 1)
    assert whole.pts[0] < .6 and 4 < seeked.pts[0] < 5.1
    for seconds in seeked.pts:
        assert whole.times([whole.index_at(seconds)])[0] == pytest.approx(seconds, abs=1e-9)
    for seconds in (10, 10.5, 11):
        a, b = whole.index_at(seconds), seeked.index_at(seconds)
        placed = correlate(whole.audio[a-2000:a+8000], seeked.audio[b-2000:b+8000], 1800)
        assert placed["conclusive"] and placed["lag_samples"] == 0
        if kind != "mpg":
            assert np.array_equal(whole.audio[a:a+4800], seeked.audio[b:b+4800])


def test_a_late_wav_window_joins_where_ffprobe_seeks_too(tmp_path):
    # Past 35 s ffprobe seeks as well, to 30 s before ffmpeg's start, so
    # neither reads the PCM in packets placed from the start of the file.
    wav = tmp_path/"long.wav"
    ffmpeg("-f", "lavfi", "-i", "anoisesrc=r=44100:d=50:a=0.2:c=pink:s=7", wav)
    late, whole = decode_window(wav, 42, 4), decode_window(wav, 2, 46)
    assert 36 < late.pts[0] <= 37
    for seconds in (42, 43.5, 45):
        a, b = whole.index_at(seconds), late.index_at(seconds)
        assert np.array_equal(whole.audio[a:a+4410], late.audio[b:b+4410])


@pytest.mark.parametrize("time_base, size, second, joins", [
    ("1/1000", 480, 10, True),          # 10 ms frames, the second at 10 ms
    ("1/1000", 480, 11, False),         # a 1 ms gap between them
    ("1/48000", 480, 480, True),        # the same, in samples
    ("1/48000", 480, 528, False),
    ("1/1000", 512, 11, False),         # 10.667 ms: milliseconds cannot show there is no gap
])
def test_a_pcm_chunk_runs_on_only_into_a_frame_that_starts_where_the_last_ends(
        monkeypatch, time_base, size, second, joins):
    # ffprobe's two PCM frames. ffmpeg's chunks: the first half of the first
    # frame, then one running from there into the second; or, so that the
    # chunk across the frames is the first, one chunk of both frames.
    frames = [{"pts": 0, "nb_samples": size}, {"pts": second, "nb_samples": size}]

    class Done:
        def __init__(self, stdout=b"", stderr=b""):
            self.stdout, self.stderr = stdout, stderr

    def stand_in(args):
        if args[0] == "ffprobe":
            return Done(json.dumps({"frames": frames}).encode())
        said = "\n".join(f"[Parsed_ashowinfo_1 @ 0x1] n:{n} pts:{pts} pts_time:{pts/48000:.6g} fmt:flt "
                         f"channels:1 chlayout:mono rate:48000 nb_samples:{count} checksum:0"
                         for n, (pts, count) in enumerate(chunks))
        return Done(np.zeros(sum(c for _, c in chunks), "<f4").tobytes(), said.encode())

    monkeypatch.setattr(sys.modules["audio_sync"], "run", stand_in)
    info = {"streams": [{"codec_type": "audio", "codec_name": "pcm_s16le", "sample_rate": "48000",
                         "time_base": time_base}]}
    for chunks in ([(0, size//2), (size//2, size)], [(0, 2*size)]):
        if joins:
            window = decode_window("pcm", 0, 1, info)
            assert window.pts == pytest.approx([pts/48000 for pts, _ in chunks])
            assert window.times([size+size//4]) == pytest.approx([(size+size//4)/48000])
        else:
            with pytest.raises(ValueError, match="associated with native timestamps|cannot associate"):
                decode_window("pcm", 0, 1, info)


def test_unsupported_edit_lists_and_empty_sample_runs_are_refused():
    def box(tag, payload):
        return struct.pack(">I4s", len(payload)+8, tag)+payload
    def edit(entries):
        return box(b"edts", box(b"elst", b"\0"*4+struct.pack(">I", len(entries))
                                +b"".join(struct.pack(">Iihh", *row) for row in entries)))
    offset, skip, _ = edit_offset(edit([(33, -1, 1, 0), (1000, 1024, 1, 0)]), 1000, 48000)
    assert float(offset) == pytest.approx(.033-1024/48000)
    assert skip == 1024
    with pytest.raises(ValueError, match="multiple"):
        edit_offset(edit([(500, 0, 1, 0), (500, 2000, 1, 0)]), 1000, 48000)
    with pytest.raises(ValueError, match="non-unit"):
        edit_offset(edit([(1000, 0, 0, 0)]), 1000, 48000)
    with pytest.raises(ValueError, match="empty"):
        expanded_table(b"\0"*4+struct.pack(">III", 1, 0, 1024))


def test_generated_mp4_retiming_preserves_payloads_and_native_edits(media,tmp_path):
    from fractions import Fraction
    from mp4_retime import retime_generated
    import importlib.util
    spec=importlib.util.spec_from_file_location('make_av_sync_probe',ROOT/'dv/make_av_sync_probe.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    generated=tmp_path/'generated.mp4'
    ffmpeg('-i',media[1],'-c:v','libx264','-preset','ultrafast','-bf','0','-c:a','copy',generated)
    original=read_timing(generated);payload=module.mdat_hash(generated);schedules={}
    for track in original:
        ds=track['durations'].copy()
        if track['type']=='audio':ds[len(ds)//2]+=48
        schedules[track['type']]={'timescale':track['timescale'],'durations':ds,
                                 'empty':Fraction(33,1000) if track['type']=='video' else Fraction(0),
                                 'media_start':track['media_start'],
                                 'visible_duration':track['edit_duration']+(Fraction(1,1000) if track['type']=='audio' else 0)}
    retime_generated(generated,schedules)
    assert module.mdat_hash(generated)==payload
    for before,after in zip(original,read_timing(generated)):
        if before['type']=='video':assert after['pts']==pytest.approx(before['pts']+.033,abs=1e-8)
        else:
            n=len(before['pts'])//2
            assert after['pts'][:n+1]==pytest.approx(before['pts'][:n+1],abs=1e-8)
            assert after['pts'][n+1:]==pytest.approx(before['pts'][n+1:]+.001,abs=1e-8)


def test_retime_rejects_reordered_template_before_writing(media,tmp_path):
    from mp4_retime import retime_generated
    from fractions import Fraction
    import shutil,hashlib
    f=tmp_path/'bframes.mp4';shutil.copyfile(media[1],f)
    digest=hashlib.sha256(f.read_bytes()).hexdigest()
    schedules={t['type']:{'timescale':t['timescale'],'durations':t['durations'],'empty':Fraction(0),
                           'media_start':t['media_start'],'visible_duration':t['edit_duration']} for t in read_timing(f)}
    with pytest.raises(ValueError,match='reordered'):retime_generated(f,schedules)
    assert hashlib.sha256(f.read_bytes()).hexdigest()==digest


def probe_index(copy, folder):
    """A DV index for `copy`: a blank DV of half as many frames as the copy
    has pictures, with NTSC's 1600/1602 sample cadence."""
    info=json.loads(run(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=nb_frames','-of','json',str(copy)]).stdout)
    pictures=int(info['streams'][0]['nb_frames']);assert pictures%2==0
    source=folder/'reference.dv'
    with source.open('wb') as f:f.truncate(pictures//2*120000)
    counts=np.array([1600,1602,1602,1602,1602]*(pictures//10+1),dtype=np.int32)[:pictures//2]
    index=folder/'index.npz';st=source.stat()
    np.savez_compressed(index,path=str(source),size=st.st_size,mtime_ns=st.st_mtime_ns,counts=counts,rate=48000,system=60)
    return index


def test_small_player_probe_matches_the_source_schedule(media,tmp_path):
    index=probe_index(media[1],tmp_path)
    out=tmp_path/'player'
    result=subprocess.run([sys.executable,str(ROOT/'dv/make_av_sync_probe.py'),'--index',str(index),'--output-dir',str(out),str(media[1])],capture_output=True,text=True)
    assert result.returncode==0,result.stdout+result.stderr
    report=json.loads((out/'probe.json').read_text());assert not report['actual_player_output_measured']
    assert all(v['correlation']>.9 for v in report['decoded_validations'])
    target=read_timing(out/'original-timestamps.mp4');reference=read_timing(media[1])
    for a,b in zip(target,reference):assert np.sort(a['pts'])==pytest.approx(np.sort(b['pts']),abs=1e-8)


# A copy with no edit lists presents its whole sample table, AAC priming
# included; the probe's audio edit must cover all of it.
def test_player_probe_of_a_copy_without_edit_lists(media, tmp_path):
    copy = tmp_path/"no-edits.mp4"
    ffmpeg("-f", "lavfi", "-i", "nullsrc=s=64x48:r=60000/1001:d=12,"
           "geq=lum='16+mod(X*13+Y*29+N*31,220)':cb=128:cr=128", "-i", media[0],
           "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-c:a", "aac", "-b:a", "192k",
           "-use_editlist", "0", copy)
    assert all(t["edit_duration"] is None for t in read_timing(copy))
    out = tmp_path/"player"
    result = subprocess.run([sys.executable, str(ROOT/"dv/make_av_sync_probe.py"), "--index",
                             str(probe_index(copy, tmp_path)), "--output-dir", str(out), str(copy)],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stdout+result.stderr
    made = {t["type"]: t for t in read_timing(out/"original-timestamps.mp4")}
    for track in read_timing(copy):
        assert np.sort(made[track["type"]]["pts"]) == pytest.approx(np.sort(track["pts"]), abs=1e-8)
    audio = next(t for t in read_timing(copy) if t["type"] == "audio")
    assert made["audio"]["edit_duration"] == Fraction(int(np.sum(audio["durations"])), audio["timescale"])
