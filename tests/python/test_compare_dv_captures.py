"""compare_dv_captures.py: how differences between two captures of one DV
recording are sorted and described. Synthetic frames cover the sorting; frames
from FFmpeg's DV encoder check the audio layout against FFmpeg's own demuxer
and the AVI path end to end. No archive access."""
import importlib.util
import json
import shutil
import struct
import subprocess
import sys
from pathlib import Path

import pytest

np = pytest.importorskip("numpy")

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "compare/compare_dv_captures.py"
spec = importlib.util.spec_from_file_location("compare_dv_captures", TOOL)
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)

needs_ffmpeg = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg not installed")

SAMPLES = 1601
SECTION_TYPES = [0, 1, 1, 2, 2, 2] + ([3] + [4] * 15) * 9


def source_pack(samples=SAMPLES, smp=0):
    return bytes([0x50, 0xC0 | (samples - 1580), 0x00, 0xC0, 0xC0 | (smp << 3)])


def source_pack_blocks(s):
    """The audio block of DIF sequence s that carries its source pack."""
    return c.AUDIO_BLOCKS[0 if s % 2 else 3]


def set_source_pack(frame, **fields):
    for s in range(10):
        frame[s, source_pack_blocks(s), 3:8] = np.frombuffer(source_pack(**fields), np.uint8)


def add_audio(frame, rng):
    """AAUX source packs where FFmpeg looks for them (even sequences in audio
    block 3, odd in block 0), no other AAUX pack, and random 16-bit samples,
    none coded 0x8000."""
    frame[:, c.AUDIO_BLOCKS, 3:8] = 0xFF
    set_source_pack(frame)
    for s in range(10):
        data = rng.integers(0, 0x7FFF, size=(9, 36), dtype=np.int32)
        frame[s, c.AUDIO_BLOCKS, 8:] = np.stack([data >> 8, data & 0xFF], axis=-1).reshape(9, 72)


def synthetic(n, seed=1):
    """n NTSC frames with the DIF section types in place and random content."""
    rng = np.random.default_rng(seed)
    frames = rng.integers(0, 256, size=(n, 10, 150, 80), dtype=np.uint8)
    for blk, sct in enumerate(SECTION_TYPES):
        frames[:, :, blk, 0] = (sct << 5) | 0x10 | 0x0F
        frames[:, :, blk, 1] = (np.arange(10) << 4)[None, :] | 0x07
    frames[:, :, c.VIDEO_BLOCKS, 3] &= 0x0F                 # no deck marks
    frames[:, 0, 0, 3] = 0x3F                               # 525/60
    for f in range(n):
        add_audio(frames[f], rng)
    return frames


class Args:
    max_decoded = 0
    max_listed = 40
    stills = None


def examine(a, b, tmp_path):
    pa, pb = tmp_path / "a.dv", tmp_path / "b.dv"
    a.tofile(pa)
    b.tofile(pb)
    cap_a, cap_b = c.Capture(str(pa), str(pa)), c.Capture(str(pb), str(pb))
    runs = c.pair_frames(c.picture_keys(cap_a), c.picture_keys(cap_b))
    return c.examine(cap_a, cap_b, runs, "test", Args())


def test_differences_outside_the_picture_and_sound_are_metadata_only(tmp_path):
    a = synthetic(4)
    b = a.copy()
    b[0, 3, 40, 0] ^= 0x03             # arbitrary bits of a video block ID
    b[1, :, 0, 4] ^= 0x10              # header block
    b[2, 5, 1, 10] ^= 0xFF             # subcode pack
    b[3, 7, 4, 20] ^= 0x01             # VAUX
    r = examine(a, b, tmp_path)
    assert r["counts"] == {"identical": 0, "metadata": 4, "picture": 0, "sound": 0}
    assert {k: v for k, v in r["metadata"].items() if v} == {"ids": 1, "header": 1, "subcode": 1, "vaux": 1}
    assert c.verdict(r, ("A", "B")) == "same picture and sound in every frame"


def test_the_log_says_what_each_metadata_difference_is(tmp_path):
    a = synthetic(6)
    a[0::2, :, 0, 4], a[1::2, :, 0, 4] = 0x58, 0x48   # a header bit that alternates frame by frame
    a[:, :, 0, 5] = 0x78
    b = a.copy()
    b[0::2, :, 0, 4], b[1::2, :, 0, 4] = 0x48, 0x58   # the same bit, one frame out of step
    b[:, :, 0, 5] = 0x70                              # and a byte that differs the same way everywhere
    a[1, 2, 1, 6:11] = [0x13, 0x01, 0x02, 0x03, 0x04]  # a timecode pack the second copy did not read
    b[1, 2, 1, 6:11] = 0xFF
    a[3, 4, 2, 14:19] = [0x62, 0x01, 0x02, 0x03, 0x04]  # a recording date both read, differently
    b[3, 4, 2, 14:19] = [0x62, 0x01, 0x02, 0x03, 0x05]
    r = examine(a, b, tmp_path)
    assert r["counts"]["metadata"] == 6 and c.verdict(r, ("A", "B")) == "same picture and sound in every frame"
    assert c.metadata_lines(r["metadata_detail"], ("A", "B")) == [
        "header block byte 4 alternates frame by frame in both copies, one frame out of step: A has 58 on "
        "even frames and 48 on odd, B the reverse, so it differs in every frame (bit 0x10)",
        "header block byte 5: 78 in A, 70 in B, in every header block (bit 0x08)",
        "subcode packs one copy holds where the other's is empty (all FF): A timecode 1",
        "subcode packs both hold with different values: recording date 1",
    ]


def test_a_block_the_deck_repeated_is_its_copy_damaged(tmp_path):
    a = synthetic(5)
    b = a.copy()
    blk = c.VIDEO_BLOCKS[20]
    a[3, 9, blk, 3:] = a[2, 9, blk, 3:]            # the first deck repeated frame 2's block
    a[3, 9, blk, 3] = (0xA << 4) | (a[2, 9, blk, 3] & 0x0F)
    r = examine(a, b, tmp_path)
    assert r["counts"]["picture"] == 1 and r["counts"]["identical"] == 4
    p = r["pictures"][0]
    assert (p["frame"], p["blocks"], p["sequences"], p["side"]) == (3, 1, [9], "first")
    assert p["first"] == {"flagged": 1, "codes": ["0xA"], "repeats_previous": 1, "repeats_next": 0}
    assert p["second"]["flagged"] == 0
    assert c.verdict(r, ("A", "B")) == "A damaged: 1 picture frame"


def test_an_unflagged_picture_difference_is_unexplained(tmp_path):
    a = synthetic(3)
    b = a.copy()
    b[1, 2, c.VIDEO_BLOCKS[5], 30] ^= 0x55
    r = examine(a, b, tmp_path)
    assert r["pictures"][0]["side"] == "neither"
    assert "unexplained: 1 picture frame" in c.verdict(r, ("A", "B"))


def test_a_status_flag_alone_is_named(tmp_path):
    a = synthetic(3)
    b = a.copy()
    b[1, 4, c.VIDEO_BLOCKS[7], 3] |= 0x70
    r = examine(a, b, tmp_path)
    p = r["pictures"][0]
    assert p["status_only"] == 1 and p["side"] == "second"


def test_unreadable_samples_are_counted_by_channel(tmp_path):
    a = synthetic(3)
    b = a.copy()
    # DIF sequence 5 carries channel 2: its block j, sample n is slot
    # SHUFFLE_525[5][j] + 90n, an odd slot.
    b[1, 5, c.AUDIO_BLOCKS[0], 8:16] = [0x80, 0x00] * 4
    r = examine(a, b, tmp_path)
    assert r["counts"]["sound"] == 1
    s = r["sounds"][0]
    assert s["unreadable_second"] == [0, 4] and s["unreadable_first"] == [0, 0]
    assert s["differ"] == [0, 4] and s["both_valid_differ"] == 0
    assert c.sound_side(s) == "second"


def test_readable_samples_that_differ_are_neither_copys_mark(tmp_path):
    a = synthetic(3)
    b = a.copy()
    b[2, 0, c.AUDIO_BLOCKS[4], 9] ^= 0x01
    r = examine(a, b, tmp_path)
    s = r["sounds"][0]
    assert s["differ"] == [1, 0] and s["both_valid_differ"] == 1 and s["max_difference"] == 1
    assert c.sound_side(s) == "neither"


def test_audio_slots_past_the_sample_count_are_metadata(tmp_path):
    a = synthetic(2)
    b = a.copy()
    # Sequence 0, audio block 2, sample 35 is slot 60 + 90 * 35 = 3210, past
    # the 2 * 1601 = 3202 slots this frame uses.
    b[0, 0, c.AUDIO_BLOCKS[2], 8 + 70] ^= 0x0F
    r = examine(a, b, tmp_path)
    assert r["counts"]["sound"] == 0 and r["metadata"]["padding"] == 1


def test_a_source_pack_that_counts_another_sample_is_a_sound_difference(tmp_path):
    # Every sample byte the same, but the second copy's pack says 1,602
    # samples per channel: FFmpeg plays one more stereo sample from it.
    a = synthetic(3)
    b = a.copy()
    set_source_pack(b[1], samples=SAMPLES + 1)
    r = examine(a, b, tmp_path)
    assert r["counts"]["sound"] == 1 and r["counts"]["metadata"] == 0
    s = r["sounds"][0]
    assert s["packs"] == [f"{SAMPLES} samples per channel, 48 kHz, 16-bit, STYPE 0",
                          f"{SAMPLES + 1} samples per channel, 48 kHz, 16-bit, STYPE 0"]
    assert s["one_copy_only"] == 2 and s["differ"] == [1, 1]
    assert c.sound_side(s) == "neither"
    assert c.verdict(r, ("A", "B")) == "unexplained: 1 sound frame"


def test_a_source_pack_with_another_rate_is_a_sound_difference(tmp_path):
    a = synthetic(2)
    b = a.copy()
    set_source_pack(b[0], smp=2)                   # 32 kHz
    s = examine(a, b, tmp_path)["sounds"][0]
    assert "32 kHz" in s["packs"][1]


def test_other_aaux_packs_stay_metadata(tmp_path):
    a = synthetic(2)
    b = a.copy()
    b[1, 2, c.AUDIO_BLOCKS[5], 3:8] = [0x51, 0x00, 0x00, 0x00, 0x00]     # a source control pack
    r = examine(a, b, tmp_path)
    assert r["counts"]["sound"] == 0 and r["metadata"]["aaux"] == 1


def test_unreadable_samples_both_copies_share_blame_neither(tmp_path):
    a = synthetic(2)
    a[1, 0, c.AUDIO_BLOCKS[1], 8:10] = [0x80, 0x00]          # unreadable in both copies alike
    b = a.copy()
    b[1, 6, c.AUDIO_BLOCKS[4], 21] ^= 0x04                   # a readable sample that differs
    s = examine(a, b, tmp_path)["sounds"][0]
    assert s["unreadable_first"] == [0, 0] and s["unreadable_second"] == [0, 0]
    assert s["unreadable_in_both"] == [1, 0]
    assert s["unreadable_first_frame"] == [1, 0] and s["unreadable_second_frame"] == [1, 0]
    assert c.sound_side(s) == "neither"
    head, details = c.sound_line(s, ("A", "B"))
    assert "1 samples unreadable in both copies alike (not a difference)" in details


def test_an_unreadable_sample_beside_a_shared_one_blames_its_copy(tmp_path):
    a = synthetic(2)
    a[1, 0, c.AUDIO_BLOCKS[1], 8:10] = [0x80, 0x00]
    b = a.copy()
    b[1, 7, c.AUDIO_BLOCKS[2], 8:10] = [0x80, 0x00]          # only the second could not read this
    s = examine(a, b, tmp_path)["sounds"][0]
    assert s["unreadable_second"] == [0, 1] and s["unreadable_first"] == [0, 0]
    assert s["unreadable_second_frame"] == [1, 1]
    assert c.sound_side(s) == "second"


def test_a_source_pack_counting_more_samples_than_the_frame_holds_falls_back_to_blocks(tmp_path):
    # One flipped bit takes 1,601 to 1,633; a 525/60 frame holds 1,620.
    a = synthetic(2)
    b = a.copy()
    set_source_pack(b[1], samples=1633)
    b[1, 3, c.AUDIO_BLOCKS[6], 30] ^= 0x10
    s = examine(a, b, tmp_path)["sounds"][0]
    assert s["kind"] == "blocks" and s["blocks"] == 1
    assert "1633 samples per channel, more than the 1620 a 525/60 frame holds" in s["note"]
    assert s["packs"][1].startswith("1633 samples per channel")
    both = b.copy()
    set_source_pack(a[1], samples=1633)                      # the same impossible pack in both
    s = examine(a, both, tmp_path)["sounds"][0]
    assert s["kind"] == "blocks" and "packs" not in s


def test_a_pair_that_fails_does_not_stop_the_batch_or_the_report(tmp_path, monkeypatch, capsys):
    a = synthetic(2)
    a.tofile(tmp_path / "a.dv")
    a.tofile(tmp_path / "b.dv")
    pairs = tmp_path / "pairs.tsv"
    pairs.write_text(f"{tmp_path / 'a.dv'}\t{tmp_path / 'b.dv'}\tbroken\n"
                     f"{tmp_path / 'a.dv'}\t{tmp_path / 'b.dv'}\tfine\n")
    real = c.compare_pair

    def fails_first(first, second, label, args, work_root):
        if label == "broken":
            raise ValueError("simulated")
        return real(first, second, label, args, work_root)
    monkeypatch.setattr(c, "compare_pair", fails_first)
    report = tmp_path / "report.json"
    assert c.main(["--pairs", str(pairs), "--report", str(report)]) == 2
    out = capsys.readouterr()
    assert "Not compared: internal error: ValueError: simulated" in out.out
    assert "Traceback" in out.err
    document = json.loads(report.read_text())
    assert [p["label"] for p in document["pairs"]] == ["broken", "fine"]
    assert document["pairs"][1]["counts"]["identical"] == 2


def test_twelve_bit_audio_is_compared_by_block_and_says_so(tmp_path):
    a = synthetic(2)
    for s in range(10):
        a[:, s, c.AUDIO_BLOCKS[0 if s % 2 else 3], 7] = 0xC1          # QU 1: 12-bit
    b = a.copy()
    b[1, 0, c.AUDIO_BLOCKS[1], 20] ^= 0x01
    s = examine(a, b, tmp_path)["sounds"][0]
    assert s["kind"] == "blocks" and s["blocks"] == 1 and "12-bit" in s["note"]


def test_a_dropped_frame_is_named_not_a_cascade(tmp_path):
    a = synthetic(8)
    b = np.delete(a, 5, axis=0)
    r = examine(a, b, tmp_path)
    assert r["counts"]["identical"] == 7 and r["counts"]["picture"] == 0
    assert r["unpaired"] == [{"kind": "first_only", "frames": [5, 1], "time": c.timestamp(5, c.Fraction(30000, 1001)),
                              "at_other": 5, "repeats_neighbour": 0}]
    assert c.verdict(r, ("A", "B")) == "1 frame not paired"


def test_a_repeated_frame_says_it_repeats(tmp_path):
    a = synthetic(6)
    b = np.insert(a, 3, a[2], axis=0)
    r = examine(a, b, tmp_path)
    # Either of the two identical frames may be the one called extra.
    assert r["unpaired"][0]["kind"] == "second_only"
    assert r["unpaired"][0]["frames"] in ([2, 1], [3, 1]) and r["unpaired"][0]["repeats_neighbour"] == 1
    assert r["counts"]["identical"] == 6


def test_deck_marks_are_counted_over_the_whole_file(tmp_path):
    a = synthetic(4)
    a[1, 0, c.VIDEO_BLOCKS[3], 3] |= 0xF0
    a[2, 3, c.AUDIO_BLOCKS[2], 8:10] = [0x80, 0x00]
    path = tmp_path / "a.dv"
    a.tofile(path)
    assert c.flagged_frames(c.Capture(str(path), str(path))) == (1, 1)


def test_raw_dv_is_told_from_containers(tmp_path):
    raw = tmp_path / "x.dv"
    synthetic(1).tofile(raw)
    assert c.is_raw_dv(str(raw))
    mov = tmp_path / "x.mov"
    mov.write_bytes(b"\x00\x00\x00\x20ftypqt  " + bytes(700))
    assert not c.is_raw_dv(str(mov))


def test_a_misframed_file_is_refused(tmp_path):
    a = synthetic(3)
    a[2, 0, 0, 0] = 0x9F                         # frame 2 does not start with a header block
    path = tmp_path / "a.dv"
    a.tofile(path)
    with pytest.raises(c.InputError, match="frame 2"):
        c.Capture(str(path), str(path))


def test_the_enlarged_area_holds_the_change_at_a_whole_scale_from_an_even_row():
    room_w, room_h = 1900, 1000
    for box in ([131, 130, 575, 215], [423, 153, 607, 383], [64, 73, 543, 279],
                [700, 470, 719, 479], [0, 0, 719, 479], [300, 200, 307, 207]):
        x0, y0, x1, y1, scale = c.enlarged_area(box, 480, room_w, room_h)
        assert 2 <= scale <= 8 and y0 % 2 == 0 and (y1 - y0 + 1) % 2 == 0, box
        assert 0 <= x0 <= box[0] and box[2] <= x1 <= 719 and 0 <= y0 <= box[1] and box[3] <= y1 <= 479, box
        assert (x1 - x0 + 1) * scale <= room_w and (y1 - y0 + 1) * scale <= room_h, box
    assert c.enlarged_area([300, 200, 307, 207], 480, room_w, room_h)[4] == 8     # one tile: as large as allowed
    assert c.enlarged_area([0, 0, 719, 479], 480, room_w, room_h)[4] == 2         # the whole frame: twice


def test_decoder_messages_count_once_per_frame():
    text = ("[dvvideo @ 0x1] Concealing bitstream errors\n    Last message repeated 13 times\n"
            "[dvvideo @ 0x2] Concealing bitstream errors\n    Last message repeated 13 times\n")
    assert c.decoder_messages(text) == {"Concealing bitstream errors": 14}


def test_times_round_to_the_nearest_millisecond():
    ntsc = c.Fraction(30000, 1001)
    assert c.timestamp(272, ntsc) == "00:00:09.076"          # 9.0757 s
    assert c.timestamp(107892, ntsc) == "00:59:59.996"       # 3599.9964 s
    assert c.timestamp(107893, ntsc) == "01:00:00.030"       # 3600.0297 s


def run_tool(*args):
    return subprocess.run([sys.executable, str(TOOL), *map(str, args)],
                          capture_output=True, text=True, stdin=subprocess.DEVNULL)


def test_a_pairs_file_line_needs_two_paths(tmp_path):
    pairs = tmp_path / "pairs.tsv"
    pairs.write_text("# comment\nonly-one-path\n")
    r = run_tool("--pairs", pairs)
    assert r.returncode == 2 and "pairs.tsv:2" in r.stderr


def test_one_input_is_a_usage_error():
    r = run_tool("only.avi")
    assert r.returncode == 2 and "Try 'compare_dv_captures.py --help'" in r.stderr


# --- with FFmpeg ----------------------------------------------------------

def encoded_frames(tmp_path, n=4):
    """n real NTSC DV frames from FFmpeg's encoder, taken with the data muxer,
    with 16-bit audio written into their audio blocks."""
    raw = tmp_path / "encoded.dv"
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                    "testsrc=size=720x480:rate=30000/1001", "-map", "0:v", "-frames:v", str(n),
                    "-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-f", "data", str(raw)], check=True)
    frames = np.fromfile(raw, np.uint8).reshape(n, 10, 150, 80).copy()
    rng = np.random.default_rng(7)
    for f in range(n):
        add_audio(frames[f], rng)
    return frames


@needs_ffmpeg
def test_samples_land_where_ffmpeg_reads_them(tmp_path):
    frames = encoded_frames(tmp_path, 1)
    frames[0, 6, c.AUDIO_BLOCKS[5], 8:10] = [0x80, 0x00]          # one unreadable sample
    data = frames[0].tobytes()
    got = subprocess.run(["ffmpeg", "-v", "error", "-f", "dv", "-i", "pipe:0", "-map", "0:a",
                          "-f", "s16le", "pipe:1"], input=data, capture_output=True, check=True).stdout
    theirs = np.frombuffer(got, np.int16).astype(np.int32)
    values, errors = c.samples_525(frames[0])
    assert len(theirs) == 2 * SAMPLES
    mine = values[:2 * SAMPLES].copy()
    assert errors[:2 * SAMPLES].sum() == 1
    mine[errors[:2 * SAMPLES]] = 0                               # FFmpeg plays 0x8000 as silence
    assert np.array_equal(mine, theirs)


@needs_ffmpeg
def test_ffmpeg_plays_as_many_samples_as_the_source_pack_counts(tmp_path):
    """Why a source pack that differs is a sound difference, and the tool says so."""
    frames = encoded_frames(tmp_path, 1)
    other = frames.copy()
    set_source_pack(other[0], samples=SAMPLES + 1)

    def played(frame):
        return len(subprocess.run(["ffmpeg", "-v", "error", "-f", "dv", "-i", "pipe:0", "-map", "0:a",
                                   "-f", "s16le", "pipe:1"], input=frame.tobytes(),
                                  capture_output=True, check=True).stdout)
    assert (played(frames[0]), played(other[0])) == (4 * SAMPLES, 4 * (SAMPLES + 1))
    frames.tofile(tmp_path / "a.dv")
    other.tofile(tmp_path / "b.dv")
    r = run_tool(tmp_path / "a.dv", tmp_path / "b.dv")
    assert r.returncode == 1 and "AAUX source packs disagree" in r.stdout


@needs_ffmpeg
def test_avi_and_raw_dv_of_the_same_frames_match_and_a_repeat_is_described(tmp_path):
    frames = encoded_frames(tmp_path, 4)
    raw = tmp_path / "first.dv"
    frames.tofile(raw)
    avi = tmp_path / "first copy.avi"
    subprocess.run(["ffmpeg", "-v", "error", "-f", "dv", "-i", str(raw), "-map", "0:v",
                    "-c", "copy", str(avi)], check=True)
    r = run_tool(raw, avi)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "same picture and sound in every frame" in r.stdout

    damaged = frames.copy()
    for blk in c.VIDEO_BLOCKS[:15]:                               # one video segment and more
        damaged[2, 4, blk, 3:] = frames[1, 4, blk, 3:]
        damaged[2, 4, blk, 3] = 0xA0 | (frames[1, 4, blk, 3] & 0x0F)
    second = tmp_path / "second.dv"
    damaged.tofile(second)
    report = tmp_path / "report.json"
    stills = tmp_path / "stills"
    r = run_tool("--first-name", "new", "--second-name", "old", "--report", report,
                 "--stills", stills, avi, second)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "old: 15 flagged by the deck as errors (status 0xA), 15 hold the previous frame's block" in r.stdout
    assert "Result: old damaged: 1 picture frame" in r.stdout
    assert report.exists() and [p.name for p in stills.iterdir()] == ["first_copy.avi_000002.png"]
    with open(stills / "first_copy.avi_000002.png", "rb") as handle:
        header = handle.read(24)
    width, height = struct.unpack(">II", header[16:24])
    assert width == c.STILL_WIDTH and 1000 < height <= c.STILL_HEIGHT   # whole frames, enlarged area below
    again = run_tool("--report", report, avi, second)
    assert again.returncode == 2 and "refusing to replace" in again.stderr
